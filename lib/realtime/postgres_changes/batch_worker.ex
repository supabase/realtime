defmodule Realtime.PostgresChanges.BatchWorker do
  @moduledoc """
  Runs a tenant's `PostgresChanges.ReplicationConnection` and authorizes and delivers the batches
  it streams through `PostgresChanges.FastlaneSender`, one at a time. A batch is acknowledged once its
  emission has finished, which starts only after the one before it. The slot gets a `_v2` suffix so it never takes
  the slot of a Postgres Changes v1 tree still running for the tenant.
  """

  use GenServer
  use Realtime.Logs

  @max_retries 6
  @check_oids_interval 60_000
  @max_visibility_delay_ms 50
  @visibility_log_after_ms 5_000
  @visibility_log_every_ms 60_000
  @cap_check_ms 1_000
  @cap_recheck_ms 60_000
  @unsupported_version "Postgres Changes requires Postgres 15.3+; upgrade the database"
  @version_check_failed "Unable to read the database's Postgres version for Postgres Changes"
  @no_wal_sender "No free replication connection for Postgres Changes"
  @event [:realtime, :postgres_changes, :poller]

  import Realtime.Helpers

  alias DBConnection.Backoff

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.Authorizer.Checks
  alias Realtime.PostgresChanges.Authorizer.Delivery
  alias Realtime.PostgresChanges.Emitter
  alias Realtime.PostgresChanges.FastlaneSender
  alias Realtime.PostgresChanges.ReplicationConnection
  alias Realtime.PostgresChanges.Replications
  alias Realtime.PostgresChanges.StreamBudget
  alias Realtime.PostgresChanges.Subscriptions

  alias Realtime.Database
  alias Realtime.RateCounter
  alias Realtime.Tenants

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(args) do
    Process.flag(:fullsweep_after, 20)
    tenant_id = args["id"]
    Process.set_label({__MODULE__, tenant_id})
    Logger.metadata(external_id: tenant_id, project: tenant_id)

    %Realtime.Api.Tenant{} = tenant = Tenants.Cache.get_tenant_by_external_id(tenant_id)
    rate_counter_args = Tenants.db_events_per_second_rate(tenant)
    extension = Realtime.PostgresCdc.filter_settings("postgres_cdc_rls", tenant.extensions)

    RateCounter.new(rate_counter_args)

    tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant)
    start_time = Realtime.Telemetry.start(@event, tenant_metadata)

    state = %{
      backoff: Backoff.new(backoff_min: 100, backoff_max: 5_000, backoff_type: :rand_exp),
      max_record_bytes: extension["poll_max_record_bytes"],
      publication: extension["publication"],
      retry_ref: nil,
      retry_count: 0,
      slot_name: extension["slot_name"] <> "_v2" <> slot_name_suffix(),
      tenant_id: tenant_id,
      tenant_metadata: tenant_metadata,
      rate_counter_args: rate_counter_args,
      subscriptions_table: args["subscriptions_table"],
      start_time: start_time,
      # Leaves one connection of the Connect pool for joins and batch queries, unless it has only one.
      rls_concurrency: max((extension["db_pool"] || 1) - 1, 1),
      conn: nil,
      orioledb: false,
      synchronous_standby: false,
      starting?: false,
      stream: nil,
      stream_ref: nil,
      batch: nil,
      # The task emitting the last batch, and the end_lsn to acknowledge once it finishes.
      emission: nil,
      unacked: nil,
      check_oid_ref: nil,
      cap_ref: nil,
      remote: FastlaneSender.start_remote(tenant_metadata)
    }

    {:ok, _} = Registry.register(__MODULE__.Registry, tenant_id, nil)
    {:ok, state, {:continue, {:connect, tenant}}}
  end

  @impl true
  def terminate(reason, %{start_time: start_time, tenant_metadata: tenant_metadata}) do
    if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
      Realtime.Telemetry.stop(@event, start_time, Map.put(tenant_metadata, :reason, reason))
    else
      Realtime.Telemetry.exception(@event, start_time, :exit, reason, [], tenant_metadata)
    end
  end

  @impl true
  def handle_continue({:connect, tenant}, state) do
    with {:ok, realtime_rls_settings} <- Database.from_tenant(tenant, "realtime_rls"),
         {:ok, conn} <- Database.connect_db(realtime_rls_settings) do
      check_server(%{state | conn: conn})
    else
      {:error, reason} ->
        log_error("ReplicationPollerConnectionFailed", reason)
        {:stop, {:shutdown, reason}, state}
    end
  end

  defp check_server(%{conn: conn, tenant_id: tenant_id} = state) do
    case Replications.server_version_num(conn) do
      {:ok, version} ->
        if Replications.pgoutput_supported?(version) do
          PostgresChanges.update_meta(tenant_id, %{poller: nil})
          prepare(reset(state))
        else
          log_error("PostgresChangesUnsupportedVersion", "server_version_num #{version}")
          PostgresChanges.update_meta(tenant_id, %{poller: {:error, @unsupported_version}})
          GenServer.stop(conn)
          {:noreply, %{state | conn: nil}, :hibernate}
        end

      {:error, reason} ->
        log_error("PostgresChangesVersionCheckFailed", reason)
        PostgresChanges.update_meta(tenant_id, %{poller: {:error, @version_check_failed}})
        retry_or_stop(state, reason, :check_server)
    end
  end

  # No stream for an empty publication: its slot would retain WAL with nothing to stream.
  defp prepare(%{conn: conn, publication: publication} = state) do
    cancel_timer(state.retry_ref)
    cancel_timer(state.check_oid_ref)
    state = %{state | retry_ref: nil, check_oid_ref: nil}

    with {:ok, oids} when map_size(oids) > 0 <- Subscriptions.fetch_publication_tables(conn, publication),
         {:ok, orioledb} <- Database.orioledb(conn) do
      StreamBudget.request_start(StreamBudget, Application.fetch_env!(:realtime, :postgres_cdc_stream_start_jitter_ms))
      {:noreply, %{state | orioledb: orioledb, starting?: true}}
    else
      {:ok, _oids} ->
        PostgresChanges.update_meta(state.tenant_id, %{poller: :ready})
        {:noreply, %{state | check_oid_ref: Process.send_after(self(), :check_oids, @check_oids_interval)}}

      {:error, error} ->
        failed(state, :prepare, error)
    end
  end

  @impl true
  def handle_info(:check_server, state), do: check_server(%{state | retry_ref: nil})
  def handle_info(:retry, state), do: prepare(%{state | retry_ref: nil})
  def handle_info(:check_oids, %{stream: nil, starting?: false} = state), do: prepare(state)
  def handle_info(:check_oids, state), do: {:noreply, %{state | check_oid_ref: nil}}

  # Starting holds one of the node's start permits, so a node restart doesn't create every slot at once.
  def handle_info(:start_permit, state) do
    opts = [
      tenant_id: state.tenant_id,
      slot_name: state.slot_name,
      publication: state.publication,
      subscriptions: state.subscriptions_table
    ]

    result = ReplicationConnection.start(self(), opts)
    StreamBudget.release_start(StreamBudget, self())
    state = %{state | starting?: false}

    case result do
      {:ok, stream} -> {:noreply, %{state | stream: stream, stream_ref: Process.monitor(stream)}}
      {:error, reason} -> start_failed(reason, state)
    end
  end

  def handle_info({:streaming, stream}, %{stream: stream} = state) do
    PostgresChanges.update_meta(state.tenant_id, %{poller: :ready})
    {:noreply, check_cap(reset(state))}
  end

  def handle_info(:check_cap, state), do: {:noreply, check_cap(%{state | cap_ref: nil})}

  def handle_info({:batch, ref, messages, xids, end_lsn}, %{batch: nil} = state) do
    batch = %{
      ref: ref,
      messages: messages,
      xids: xids,
      end_lsn: end_lsn,
      decoded: nil,
      read_us: 0,
      at: now_ms(),
      delay: 1,
      logged_at: nil
    }

    step(%{state | batch: batch})
  end

  def handle_info(:batch_step, %{batch: %{}} = state), do: step(%{state | retry_ref: nil})

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{stream_ref: ref} = state) do
    log_error("PoolingReplicationError", "the stream stopped: #{inspect(reason)}")
    exception(state, :read, reason)
    lost(state, reason)
    cancel_timer(state.retry_ref)
    cancel_timer(state.cap_ref)
    state = %{state | stream: nil, stream_ref: nil, batch: nil, unacked: nil, retry_ref: nil, cap_ref: nil}
    retry_or_stop(state, reason)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{emission: %{ref: ref}} = state) do
    Delivery.emission_failed(state.tenant_id, reason)
    {:noreply, ack(%{state | emission: nil})}
  end

  def handle_info({ref, _handled}, %{emission: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, ack(%{state | emission: nil})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp start_failed(%Postgrex.Error{postgres: %{code: :duplicate_object, message: message}} = error, state) do
    log_error("ReplicationSlotBeingUsed", message)
    exception(state, :prepare, :duplicate_object)

    if state.retry_count > 3 do
      case Replications.terminate_backend(state.conn, state.slot_name) do
        {:ok, :terminated} -> Logger.warning("Replication slot in use - terminating")
        {:error, :slot_not_found} -> Logger.warning("Replication slot not found")
        {:error, error} -> Logger.warning("Error terminating backend: #{inspect(error)}")
      end
    end

    retry_or_stop(state, error)
  end

  # Joins fail with a clear error while no replication connection is free, and the worker keeps
  # trying instead of stopping the tree.
  defp start_failed(:max_wal_senders_reached, %{retry_count: retry_count} = state) when retry_count >= @max_retries do
    PostgresChanges.update_meta(state.tenant_id, %{poller: {:error, @no_wal_sender}})
    {:noreply, schedule_retry(state, :retry)}
  end

  defp start_failed(reason, state), do: failed(state, :prepare, reason)

  defp failed(state, kind, reason, message \\ :retry) do
    log_error(if(kind == :prepare, do: "PoolingReplicationPreparationError", else: "PoolingReplicationError"), reason)
    exception(state, kind, reason)
    retry_or_stop(state, reason, message)
  end

  defp exception(%{tenant_metadata: tenant_metadata}, kind, reason),
    do: Realtime.Telemetry.execute(@event ++ [kind, :exception], %{}, Map.put(tenant_metadata, :reason, reason))

  # Without the pool nothing is acknowledged, so the batch stays held for however long that lasts.
  defp step(state) do
    case rls_pool(state) do
      {:ok, rls_pool} ->
        state |> decode() |> settle(rls_pool)

      {:error, reason} ->
        log_error("RlsPoolUnavailable", reason)
        {:noreply, schedule_retry(state, :batch_step)}
    end
  end

  defp decode(%{batch: %{decoded: nil} = batch} = state) do
    subscriptions = Replications.subscriptions(state.subscriptions_table)
    {us, changes} = :timer.tc(Replications, :decode, [batch.messages, subscriptions])
    %{state | batch: %{batch | messages: nil, decoded: {changes, subscriptions}, read_us: us}}
  end

  defp decode(state), do: state

  defp settle(%{batch: %{decoded: {[], _subscriptions}}} = state, _rls_pool), do: batch_done(state, state.emission)

  # A commit reaches the stream before it is visible, so its rows wait until it is.
  defp settle(%{batch: batch} = state, rls_pool) do
    conn = query_conn(state, {:ok, rls_pool})
    {_changes, {_cache_key, by_relid}} = batch.decoded
    {us, settled} = :timer.tc(Replications, :settle, [conn, batch.xids, Map.keys(by_relid)])
    state = %{state | batch: %{batch | read_us: batch.read_us + us}}

    case settled do
      {:ok, %{visible?: visible?, catalog: catalog, synchronous_standby: synchronous_standby}} ->
        state = note_standby(state, synchronous_standby)
        if visible? or state.orioledb, do: authorize(state, conn, rls_pool, catalog), else: wait_visible(state)

      {:error, reason} ->
        failed(state, :read, reason, :batch_step)
    end
  end

  defp wait_visible(%{batch: batch} = state) do
    now = now_ms()

    logged_at =
      if now - batch.at >= @visibility_log_after_ms and
           (batch.logged_at == nil or now - batch.logged_at >= @visibility_log_every_ms) do
        log_warning("CdcVisibilityWait", "changes waited #{now - batch.at}ms for their transactions to become visible")
        now
      else
        batch.logged_at
      end

    retry_ref = Process.send_after(self(), :batch_step, batch.delay)
    batch = %{batch | delay: min(batch.delay * 2, @max_visibility_delay_ms), logged_at: logged_at}
    {:noreply, %{state | batch: batch, retry_ref: retry_ref}}
  end

  defp authorize(%{batch: batch} = state, conn, rls_pool, catalog) do
    %{tenant_metadata: tenant_metadata, rate_counter_args: rate_counter_args, remote: remote} = state
    {changes, subscriptions} = batch.decoded
    Realtime.Telemetry.execute(@event ++ [:read, :stop], %{duration: batch.read_us}, tenant_metadata)

    opts = [
      catalog: catalog,
      max_record_bytes: state.max_record_bytes,
      rls_pool: rls_pool,
      previous: state.emission,
      emit: &Emitter.emit_rows(&1, &2, tenant_metadata, rate_counter_args, remote)
    ]

    case Replications.authorize(conn, changes, subscriptions, opts) do
      {:ok, emission} -> batch_done(state, emission)
      {:error, reason} -> failed(state, :read, reason, :batch_step)
    end
  end

  # A new emission starts only after the one before it, so what waited on that one is delivered.
  defp batch_done(%{batch: batch} = state, emission) do
    send(state.stream, {:batch_done, batch.ref})
    state = if emission == state.emission, do: state, else: ack(state)
    state = reset(%{state | batch: nil, emission: emission, unacked: batch.end_lsn || state.unacked})
    {:noreply, if(emission, do: state, else: ack(state))}
  end

  defp ack(%{unacked: nil} = state), do: state

  defp ack(%{unacked: lsn} = state) do
    send(state.stream, {:ack, lsn})
    %{state | unacked: nil}
  end

  # A standby showing up between cap checks is checked at once rather than at the next one.
  defp note_standby(%{synchronous_standby: false} = state, true) do
    if state.orioledb do
      log_warning(
        "SyncStandbyUnsupported",
        "Commits wait for a synchronous standby, but OrioleDB transactions cannot be deferred until they are visible"
      )
    end

    check_cap(%{state | synchronous_standby: true})
  end

  defp note_standby(state, synchronous_standby), do: %{state | synchronous_standby: synchronous_standby}

  # The stream acknowledges nothing until it has a cap, and while synchronous_standby_names is set
  # the cap follows the other standbys every second.
  defp check_cap(%{stream: nil} = state), do: state

  defp check_cap(state) do
    cancel_timer(state.cap_ref)

    interval =
      case Replications.ack_cap(query_conn(state, rls_pool(state)), state.slot_name) do
        {:ok, %{cap: :unknown}} ->
          @cap_check_ms

        {:ok, %{cap: cap, synchronous_standby: synchronous_standby}} ->
          send(state.stream, {:ack_cap, cap})
          if synchronous_standby, do: @cap_check_ms, else: @cap_recheck_ms

        {:error, reason} ->
          log_error("SynchronousStandbyCheckFailed", reason)
          @cap_check_ms
      end

    %{state | cap_ref: Process.send_after(self(), :check_cap, interval)}
  end

  # A new slot starts at the current position, so what the old one held is lost.
  defp lost(%{tenant_id: tenant_id}, :slot_lag_too_high), do: PostgresChanges.undelivered(tenant_id, :slot_lag)
  defp lost(%{batch: nil}, _reason), do: :ok
  defp lost(%{tenant_id: tenant_id}, _reason), do: PostgresChanges.undelivered(tenant_id, :connection_lost)

  defp rls_pool(%{tenant_id: tenant_id, rls_concurrency: concurrency}) do
    with {:ok, pool} <- Realtime.Tenants.Connect.lookup_or_start_connection(tenant_id),
         do: {:ok, Checks.pool(pool, concurrency, tenant_id)}
  end

  # A Connect pool on another node can't be queried from here, so the worker's own connection is used.
  defp query_conn(_state, {:ok, %{pool: pool}}) when node(pool) == node(), do: pool
  defp query_conn(%{conn: conn}, _rls_pool), do: conn

  # A :shutdown stop keeps the :transient child from restarting, so the tenant's tree winds down.
  defp retry_or_stop(state, reason, message \\ :retry)

  defp retry_or_stop(%{retry_count: retry_count} = state, reason, _message) when retry_count >= @max_retries do
    log_error("ReplicationPollerMaxRetriesReached", reason)
    {:stop, {:shutdown, :max_retries_reached}, state}
  end

  defp retry_or_stop(state, _reason, message),
    do: {:noreply, %{schedule_retry(state, message) | retry_count: state.retry_count + 1}}

  defp schedule_retry(state, message) do
    {timeout, backoff} = Backoff.backoff(state.backoff)
    %{state | backoff: backoff, retry_ref: Process.send_after(self(), message, timeout)}
  end

  defp reset(state), do: %{state | retry_count: 0, backoff: Backoff.reset(state.backoff)}

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp slot_name_suffix do
    case Application.get_env(:realtime, :slot_name_suffix) do
      nil -> ""
      slot_name_suffix -> "_" <> slot_name_suffix
    end
  end
end
