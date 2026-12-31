defmodule Realtime.PostgresChanges.ReplicationConnection do
  @moduledoc """
  Streams a tenant's temporary pgoutput slot and hands committed changes to subscribed tables to
  its worker in batches, one at a time. WAL is acknowledged only once the worker has delivered it,
  so Postgres keeps whatever is buffered, in flight or paused.

  The worker gets `{:streaming, stream}` once replication starts, then
  `{:batch, ref, messages, xids, end_lsn | nil}`, and answers `{:batch_done, ref}` when it
  has delivered the batch and `{:ack, end_lsn}` once that delivery has settled. Only the batch that
  holds a transaction's commit carries its `end_lsn`.

  Nothing is acknowledged until the worker sends `{:ack_cap, cap}`. With `nil` acknowledgements
  follow delivery. With a position the stream is a synchronous standby candidate: it acknowledges
  what it received up to that position, whatever has been delivered, so it never releases a
  commit before the real standbys have it, and never holds one back waiting on its own delivery.
  """
  use Postgrex.ReplicationConnection
  use Realtime.Logs

  import Realtime.Adapters.Postgres.Protocol

  alias Realtime.Adapters.Postgres.Protocol.KeepAlive
  alias Realtime.Adapters.Postgres.Protocol.Write
  alias Realtime.Database
  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.StreamBudget
  alias Realtime.PostgresChanges.Subscriptions
  alias Realtime.Tenants.Cache
  alias Realtime.Tenants.ReplicationConnection.Watchdog

  @application_name "realtime_postgres_changes"
  @max_status_ms 10_000

  @spec start(pid(), keyword()) :: {:ok, pid()} | {:error, :max_wal_senders_reached | term()}
  def start(worker, opts) do
    opts =
      Keyword.validate!(opts, [
        :tenant_id,
        :slot_name,
        :publication,
        :subscriptions,
        buffer_bytes: Application.fetch_env!(:realtime, :postgres_cdc_stream_buffer_bytes),
        window_ms: Application.fetch_env!(:realtime, :postgres_cdc_commit_window_ms),
        budget: StreamBudget,
        query_timeout: 30_000,
        status_ms: nil
      ])

    tenant = Cache.get_tenant_by_external_id(Keyword.fetch!(opts, :tenant_id))
    tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant)

    state =
      opts
      |> Map.new()
      |> Map.merge(%{
        worker: worker,
        tenant_metadata: tenant_metadata,
        budget_server: opts[:budget],
        budget: nil,
        step: :disconnected,
        version: nil,
        relids: MapSet.new(),
        relations: %{},
        txn: nil,
        queue: :queue.new(),
        queue_bytes: 0,
        window_ref: nil,
        in_flight: nil,
        sent_lsn: 0,
        skip_lsn: 0,
        wal_end: 0,
        received: 0,
        ack: 0,
        cap: :unknown,
        paused: nil,
        budget_waiting?: false
      })

    with {:ok, db} <- Database.from_tenant(tenant, @application_name, :stop),
         connection_opts = Database.replication_connection_opts(db, @application_name, []),
         {:ok, pid} <- start_link(state, connection_opts) do
      {:ok, pid}
    else
      {:error, %Postgrex.Error{postgres: %{pg_code: pg_code}}} when is_max_wal_senders(pg_code) ->
        no_wal_sender(tenant_metadata)
        {:error, :max_wal_senders_reached}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec health_check(pid(), timeout()) :: :ok | no_return()
  def health_check(pid, timeout), do: Postgrex.ReplicationConnection.call(pid, :health_check, timeout)

  @impl true
  def init(state) do
    Process.monitor(state.worker)
    Logger.metadata(external_id: state.tenant_id, project: state.tenant_id)

    {:ok, _watchdog} =
      Watchdog.start_link(
        parent_pid: self(),
        tenant_id: state.tenant_id,
        replication_slot_name: state.slot_name
      )

    {:ok, %{state | budget: StreamBudget.register(state.budget_server)}}
  end

  @impl true
  def handle_connect(state) do
    Process.flag(:trap_exit, false)
    Process.set_label({__MODULE__, state.tenant_id})
    query = "SELECT setting FROM pg_settings WHERE name = 'wal_sender_timeout'"
    {:query, query, [timeout: state.query_timeout], %{state | step: :wal_sender_timeout}}
  end

  @impl true
  def handle_result(%Postgrex.Error{postgres: %{pg_code: pg_code}}, state) when is_max_wal_senders(pg_code) do
    no_wal_sender(state.tenant_metadata)
    {:disconnect, :max_wal_senders_reached}
  end

  def handle_result(%Postgrex.Error{} = error, _state), do: {:disconnect, error}

  def handle_result([%Postgrex.Result{rows: [[timeout_ms]]}], %{step: :wal_sender_timeout} = state) do
    query = create_temporary_slot(state.slot_name, "pgoutput")
    state = %{state | step: :create_slot, status_ms: state.status_ms || status_ms(String.to_integer(timeout_ms))}
    {:query, query, [timeout: state.query_timeout], state}
  end

  def handle_result([%Postgrex.Result{}], %{step: :create_slot} = state) do
    send(state.worker, {:streaming, self()})
    Process.send_after(self(), :status, state.status_ms)
    {:stream, start_replication(state.slot_name, state.publication, 1), [], %{state | step: :streaming}}
  end

  @impl true
  def handle_data(data, state) when is_keep_alive(data) do
    %KeepAlive{wal_end: wal_end, reply: reply} = parse(data)
    state = idle_ack(%{state | wal_end: max(state.wal_end, wal_end), received: max(state.received, wal_end)})
    {:noreply, if(reply == :now, do: status(state), else: []), state}
  end

  def handle_data(data, state) when is_write(data) do
    %Write{message: message} = parse(data)
    state = message |> message(state) |> maybe_send_batch()

    case pause_reason(state) do
      nil -> {:noreply, [], state}
      reason -> {:pause, [], pause(state, reason)}
    end
  end

  def handle_data(_data, state), do: {:noreply, [], state}

  @impl true
  def handle_info({:batch_done, ref}, %{in_flight: %{ref: ref, bytes: bytes}} = state) do
    StreamBudget.add(state.budget, -bytes)
    %{state | in_flight: nil} |> maybe_send_batch() |> idle_ack() |> maybe_resume()
  end

  def handle_info({:ack, lsn}, state) when is_integer(lsn) do
    state = idle_ack(%{state | ack: max(state.ack, lsn)})
    {:noreply, status(state), state}
  end

  def handle_info({:ack_cap, cap}, state) do
    state = %{state | cap: cap}
    {:noreply, status(state), state}
  end

  def handle_info(:window, state), do: %{state | window_ref: nil} |> maybe_send_batch(true) |> maybe_resume()

  def handle_info(:status, state) do
    Process.send_after(self(), :status, state.status_ms)
    {:noreply, status(state), state}
  end

  def handle_info(:budget_check, state), do: maybe_resume(%{state | budget_waiting?: false})

  # A worker that stops because its tenant has no subscribers leaves nobody to miss anything.
  def handle_info({:DOWN, _ref, :process, worker, reason}, %{worker: worker} = state) do
    if reason not in [:normal, :shutdown], do: lost(state, if(state.in_flight, do: 1, else: 0))
    {:disconnect, :shutdown}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:health_check, from, state) do
    Postgrex.ReplicationConnection.reply(from, :ok)
    {:noreply, state}
  end

  # The batch the worker holds is its to count.
  @impl true
  def handle_disconnect(state) do
    if Process.alive?(state.worker), do: lost(state, 0)
    {:noreply, %{state | step: :disconnected}}
  end

  defp lost(state, in_flight) do
    lost = in_flight + :queue.len(state.queue) + if(state.txn && state.txn.kept > 0, do: 1, else: 0)
    if lost > 0, do: PostgresChanges.undelivered(state.tenant_id, :connection_lost, lost)
  end

  # Replication starts inside start_link, so a failure there is an exit the caller must not die of.
  defp start_link(state, connection_opts) do
    trap_exit = Process.flag(:trap_exit, true)

    try do
      with {:ok, pid} <- Postgrex.ReplicationConnection.start_link(__MODULE__, state, connection_opts) do
        Process.unlink(pid)
        {:ok, pid}
      end
    after
      Process.flag(:trap_exit, trap_exit)
    end
  end

  defp message(<<?B, _final_lsn::64, _timestamp::64, xid::32>> = begin, state) do
    %{state | txn: new_part(xid, begin, state.relations)}
  end

  # Relations go into the transaction whatever the table: a later change may be to a table
  # subscribed in between, and pgoutput sends each relation only once per session.
  defp message(<<?R, relid::32, _::binary>> = relation, %{txn: txn} = state) do
    relation = :binary.copy(relation)
    state = %{state | relations: Map.put(state.relations, relid, relation)}
    if txn, do: keep(state, relation, nil), else: state
  end

  defp message(<<action, relid::32, _::binary>> = change, state) when action in [?I, ?U, ?D] do
    state = refresh(state)

    if MapSet.member?(state.relids, relid),
      do: state |> keep(:binary.copy(change), relid) |> split(),
      else: state
  end

  defp message(<<?C, _flags, _commit_lsn::64, end_lsn::64, _timestamp::64>>, %{txn: txn} = state) do
    state = %{state | txn: nil, received: max(state.received, end_lsn)}

    if txn.kept > 0 or txn.split? do
      enqueue(state, %{txn | end_lsn: end_lsn})
    else
      StreamBudget.add(state.budget, -txn.bytes)
      idle_ack(%{state | skip_lsn: end_lsn})
    end
  end

  defp message(_message, state), do: state

  defp new_part(xid, begin, relations) do
    %{
      xid: xid,
      begin: begin,
      relations: relations,
      messages: [],
      relids: MapSet.new(),
      bytes: 0,
      kept: 0,
      split?: false,
      end_lsn: nil,
      at: nil
    }
  end

  defp keep(%{txn: txn} = state, message, relid) do
    size = byte_size(message)
    StreamBudget.add(state.budget, size)

    txn = %{txn | messages: [message | txn.messages], bytes: txn.bytes + size}
    txn = if relid, do: %{txn | relids: MapSet.put(txn.relids, relid), kept: txn.kept + 1}, else: txn
    %{state | txn: txn}
  end

  # A transaction larger than the buffer goes out in parts, each starting with its BEGIN.
  # With a batch in flight and parts already queued, the stream pauses instead of splitting again.
  defp split(%{txn: txn} = state) do
    if buffered(state) >= state.buffer_bytes and (state.in_flight == nil or :queue.is_empty(state.queue)) do
      state = enqueue(state, txn)
      %{state | txn: %{new_part(txn.xid, txn.begin, state.relations) | split?: true}}
    else
      state
    end
  end

  defp enqueue(state, part) do
    part = %{part | at: System.monotonic_time(:millisecond)}
    state = %{state | queue: :queue.in(part, state.queue), queue_bytes: state.queue_bytes + part.bytes}

    if state.window_ref == nil and state.window_ms > 0,
      do: start_window(state, state.window_ms),
      else: state
  end

  defp refresh(%{subscriptions: table, version: version} = state) do
    case Subscriptions.version(table) do
      ^version -> state
      new -> %{state | version: new, relids: Subscriptions.relids(table)}
    end
  end

  defp buffered(%{txn: nil, queue_bytes: queue_bytes}), do: queue_bytes
  defp buffered(%{txn: txn, queue_bytes: queue_bytes}), do: queue_bytes + txn.bytes

  # One batch is in flight at a time. The next goes out once its window is over or the buffer is full.
  defp maybe_send_batch(state, window_elapsed? \\ false)

  defp maybe_send_batch(%{in_flight: nil} = state, window_elapsed?) do
    waited_ms = oldest_ms(state.queue)

    cond do
      waited_ms == nil -> state
      window_elapsed? or state.queue_bytes >= state.buffer_bytes or waited_ms >= state.window_ms -> send_batch(state)
      true -> state
    end
  end

  defp maybe_send_batch(state, _window_elapsed?), do: state

  defp send_batch(state) do
    {parts, queue} = take(state.queue, state.buffer_bytes, [], 0)
    {messages, _sent_relations} = Enum.flat_map_reduce(parts, %{}, &part_messages/2)
    bytes = Enum.sum_by(parts, & &1.bytes)
    end_lsn = parts |> Enum.reverse() |> Enum.find_value(& &1.end_lsn)
    xids = parts |> Enum.map(& &1.xid) |> Enum.dedup()
    ref = make_ref()

    send(state.worker, {:batch, ref, messages, xids, end_lsn})
    if state.window_ref, do: Process.cancel_timer(state.window_ref)

    state = %{
      state
      | queue: queue,
        queue_bytes: state.queue_bytes - bytes,
        in_flight: %{ref: ref, bytes: bytes},
        window_ref: nil,
        sent_lsn: max(state.sent_lsn, end_lsn || 0)
    }

    case oldest_ms(queue) do
      nil -> state
      waited_ms -> start_window(state, max(state.window_ms - waited_ms, 0))
    end
  end

  defp start_window(state, ms), do: %{state | window_ref: Process.send_after(self(), :window, ms)}

  # How long the oldest queued part has waited.
  defp oldest_ms(queue) do
    case :queue.peek(queue) do
      {:value, %{at: at}} -> System.monotonic_time(:millisecond) - at
      :empty -> nil
    end
  end

  defp take(queue, max_bytes, acc, bytes) do
    case :queue.peek(queue) do
      {:value, part} when acc == [] or bytes + part.bytes <= max_bytes ->
        take(:queue.drop(queue), max_bytes, [part | acc], bytes + part.bytes)

      _ ->
        {Enum.reverse(acc), queue}
    end
  end

  # Each part starts with the relations its changes need as they were at its BEGIN, unless the
  # batch already sent that same relation.
  defp part_messages(part, sent) do
    {relations, sent} =
      Enum.reduce(part.relids, {[], sent}, fn relid, {relations, sent} ->
        case {part.relations, sent} do
          {%{^relid => relation}, %{^relid => relation}} -> {relations, sent}
          {%{^relid => relation}, _} -> {[relation | relations], Map.put(sent, relid, relation)}
          _ -> {relations, sent}
        end
      end)

    {relations ++ [part.begin | Enum.reverse(part.messages)], sent}
  end

  defp idle_ack(%{txn: nil, in_flight: nil, queue_bytes: 0, ack: ack, sent_lsn: sent_lsn} = state)
       when ack >= sent_lsn do
    if :queue.is_empty(state.queue), do: %{state | ack: Enum.max([ack, state.skip_lsn, state.wal_end])}, else: state
  end

  defp idle_ack(state), do: state

  defp pause_reason(%{paused: :node_budget} = state) do
    if buffered(state) > 0 and StreamBudget.over?(state.budget, :resume),
      do: :node_budget,
      else: pause_reason(%{state | paused: nil})
  end

  defp pause_reason(state) do
    cond do
      state.in_flight != nil and buffered(state) >= state.buffer_bytes -> :buffer
      buffered(state) > 0 and StreamBudget.over?(state.budget, :pause) -> :node_budget
      true -> nil
    end
  end

  defp pause(state, reason) do
    :telemetry.execute(
      [:realtime, :postgres_changes, :stream, :paused],
      %{count: 1},
      Map.put(state.tenant_metadata, :reason, reason)
    )

    wait_for_budget(%{state | paused: reason})
  end

  defp wait_for_budget(%{paused: :node_budget, budget_waiting?: false} = state) do
    StreamBudget.wait(state.budget)
    %{state | budget_waiting?: true}
  end

  defp wait_for_budget(state), do: state

  defp maybe_resume(%{paused: nil} = state), do: {:noreply, state}

  defp maybe_resume(%{paused: paused} = state) do
    case pause_reason(state) do
      nil -> {:resume, %{state | paused: nil}}
      ^paused -> {:noreply, wait_for_budget(state)}
      reason -> {:noreply, pause(state, reason)}
    end
  end

  defp status(state) do
    lsn = flushed(state)
    standby_status(lsn, lsn, lsn, :later)
  end

  defp flushed(%{cap: :unknown}), do: 0
  defp flushed(%{cap: nil, ack: ack}), do: ack
  defp flushed(%{cap: cap, received: received}), do: min(received, cap)

  defp status_ms(0), do: @max_status_ms
  defp status_ms(timeout_ms), do: min(@max_status_ms, max(div(timeout_ms, 3), 1))

  defp no_wal_sender(tenant_metadata) do
    log_error("PostgresChangesNoWalSender", "no free replication connection for Postgres Changes")
    :telemetry.execute([:realtime, :postgres_changes, :no_wal_sender], %{count: 1}, tenant_metadata)
  end
end
