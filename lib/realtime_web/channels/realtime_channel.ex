defmodule RealtimeWeb.RealtimeChannel do
  @moduledoc """
  Used for handling channels and subscriptions.
  """
  use RealtimeWeb, :channel
  use RealtimeWeb.RealtimeChannel.Logging

  require RealtimeWeb.RealtimeChannel.PresenceHandler

  alias DBConnection.Backoff

  alias Forum.Muster

  alias Realtime.Api.Message
  alias Realtime.Api.Tenant
  alias Realtime.FeatureFlags
  alias Realtime.GenCounter
  alias Realtime.Helpers
  alias Realtime.PostgresCdc
  alias Realtime.RateCounter
  alias Realtime.SignalHandler
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Cache
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.NodeJoinBudget
  alias Realtime.TokenBucket
  alias Realtime.UsersCounter

  alias RealtimeWeb.Channels.Payloads.Broadcast.Replay
  alias RealtimeWeb.Channels.Payloads.Join
  alias RealtimeWeb.ChannelsAuthorization
  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.RealtimeChannel.AccessTokenErrors
  alias RealtimeWeb.RealtimeChannel.BroadcastErrors
  alias RealtimeWeb.RealtimeChannel.BroadcastHandler
  alias RealtimeWeb.RealtimeChannel.FastlaneSender
  alias RealtimeWeb.RealtimeChannel.JoinErrors
  alias RealtimeWeb.RealtimeChannel.PostgresChangesErrors
  alias RealtimeWeb.RealtimeChannel.PresenceErrors
  alias RealtimeWeb.RealtimeChannel.PresenceHandler
  alias RealtimeWeb.RealtimeChannel.ReplayHoldSender
  alias RealtimeWeb.RealtimeChannel.TokenRecheckErrors
  alias RealtimeWeb.RequestMetrics

  # A JWT `exp` can be arbitrarily far in the future and `Process.send_after/3` rejects delays past
  # Erlang's maximum supported time value, so the re-confirmation timer is capped at this interval.
  @confirm_token_ms_max_interval :timer.hours(1)
  @replication_ready_check_interval 500
  @postgres_subscribe_backoff_min 100
  @postgres_subscribe_backoff_max 1_000
  @postgres_subscribe_fatal_reasons [:malformed_subscription_params, :subscription_insert_failed]
  @postgres_cdc_down Realtime.Syn.PostgresCdc.down_event()
  @node_join_budget_flag "node_join_budget"
  @socket_join_limit_flag "socket_join_limit"

  @impl true
  def join("realtime:", _params, socket), do: fail_join(socket, {:error, :topic_name_required})

  def join("realtime:" <> _ = topic, params, socket) do
    Process.set_label({__MODULE__, socket.assigns[:tenant], topic})

    case attempt_join(topic, params, socket) do
      {:join_failed, error, join_socket} ->
        fail_join(join_socket, error)

      joined ->
        RequestMetrics.record(:join, :ws, socket.assigns.tenant, :success)
        joined
    end
  catch
    # attempt_join/3 rescues exceptions only. An exit or throw still crashes the join, as before.
    class, reason ->
      RequestMetrics.record(:join, :ws, socket.assigns.tenant, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  # The socket's join bucket is checked before anything else. The rescue covers only the join itself, so an
  # exception in fail_join/2 does not fail the join a second time.
  defp attempt_join(topic, params, socket) do
    with :ok <- take_join_token(socket) do
      join_topic(topic, params, socket)
    else
      error -> {:join_failed, error, socket}
    end
  rescue
    e -> {:join_failed, {:error, {:exception, e}}, socket}
  end

  # The flag is read on every join so switching it off takes effect without sockets reconnecting
  defp take_join_token(%{assigns: %{tenant: tenant_id}, private: %{join_bucket: join_bucket}}) do
    if FeatureFlags.enabled?(@socket_join_limit_flag, tenant_id) and TokenBucket.take(join_bucket) == :error,
      do: {:error, :too_many_socket_joins},
      else: :ok
  end

  defp join_topic("realtime:" <> sub_topic = topic, params, socket) do
    %{
      assigns: %{tenant: tenant_id, log_level: log_level},
      channel_pid: channel_pid,
      serializer: serializer,
      transport_pid: transport_pid
    } = socket

    Process.flag(:max_heap_size, max_heap_size())
    Process.flag(:fullsweep_after, fullsweep_after())
    Logger.metadata(external_id: tenant_id, project: tenant_id)
    Logger.put_process_level(self(), log_level)

    muster_join_task = maybe_start_muster_join(tenant_id, transport_pid)

    join =
      case Join.validate(params) do
        {:ok, join} ->
          join

        {:error, :invalid_join_payload, errors} ->
          log_params =
            params
            |> Map.put("access_token", "<redacted>")
            |> Map.put("user_token", "<redacted>")
            |> redact_presence_key()

          log_error(socket, "InvalidJoinPayload", %{changeset_errors: errors, params: log_params})
          %Join{} |> Join.changeset(params) |> Ecto.Changeset.apply_changes()
      end

    socket =
      socket
      |> assign_access_token(params)
      |> assign(:private?, Join.private?(join))
      |> assign(:policies, nil)

    with :ok <- SignalHandler.shutdown_in_progress?(),
         :ok <- Join.validate_presence_key(join),
         {:ok, tenant} <- Cache.fetch_tenant_by_external_id(tenant_id),
         socket = assign(socket, PresenceHandler.join(join, tenant)),
         :ok <- only_private?(tenant, socket),
         :ok <- limit_max_users(tenant, transport_pid),
         :ok <- limit_node_joins(tenant),
         :ok <- count_join(tenant),
         :ok <- limit_channels(tenant, socket),
         {:ok, claims, confirm_token_ref} <- confirm_token(socket),
         socket = assign_authorization_context(socket, sub_topic, claims),
         {:ok, db_conn} <- Connect.lookup_or_start_connection(tenant_id),
         {:ok, socket} <- maybe_assign_policies(sub_topic, db_conn, socket),
         :ok <- can_replay?(params["config"], sub_topic, socket),
         tenant_topic = Tenants.tenant_topic(tenant_id, sub_topic, !socket.assigns.private?),
         pubsub_topics = [tenant_topic, "realtime:operations:" <> tenant_id],
         held? = hold_live_messages(params["config"], pubsub_topics),
         tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant),
         {:ok, replayed_message_ids} <-
           maybe_replay_messages(params["config"], sub_topic, db_conn, tenant_metadata, socket.assigns.private?) do
      # fastlane subscription
      sender = fastlane_sender(socket, replayed_message_ids)

      for pubsub_topic <- pubsub_topics do
        RealtimeWeb.Endpoint.subscribe(pubsub_topic, sender: sender)
        if held?, do: Phoenix.PubSub.unsubscribe_sender(Realtime.PubSub, pubsub_topic, ReplayHoldSender.sender())
      end

      # The replay was already sent to this process by maybe_replay_messages/5, so the held messages go after it
      if held?, do: send(self(), {:held_messages, receive_held_messages([])})

      replication_ready_opt_in? = Join.replication_ready?(join)

      is_new_api = new_api?(params)

      pg_change_params = pg_change_params(is_new_api, params, channel_pid, claims, sub_topic)

      opts = %{
        is_new_api: is_new_api,
        pg_change_params: pg_change_params,
        transport_pid: transport_pid,
        serializer: serializer,
        topic: topic,
        tenant: tenant_id
      }

      postgres_cdc_subscribe(tenant, opts)

      state = %{postgres_changes: add_id_to_postgres_changes(pg_change_params)}

      assigns = %{
        ack_broadcast: Join.ack_broadcast?(join),
        confirm_token_ref: confirm_token_ref,
        is_new_api: is_new_api,
        pg_sub_ref: nil,
        pg_change_params: pg_change_params,
        self_broadcast: Join.self_broadcast?(join),
        tenant_topic: tenant_topic,
        channel_name: sub_topic,
        fastlane_sender: sender,
        replayed_message_ids: replayed_message_ids,
        access_token_verified_at: nil,
        pending_access_token: nil
      }

      assigns =
        if replication_ready_opt_in? do
          send(self(), :notify_replication_ready)

          Map.merge(assigns, %{
            replication_ready_notified?: false,
            replication_ready_deadline: System.monotonic_time(:millisecond) + replication_ready_timeout()
          })
        else
          assigns
        end

      tenant |> Tenants.events_per_second_rate() |> RateCounter.new()

      socket = assign(socket, PresenceHandler.join_rate_limits(tenant))

      socket =
        if socket.assigns.presence_enabled? do
          send(self(), :sync_presence)
          PresenceHandler.stamp_join_started_at(socket)
        else
          socket
        end

      with :ok <- await_muster_join(muster_join_task),
           :ok <- start_postgres_subscribe(socket, join, tenant, pg_change_params) do
        UsersCounter.add(transport_pid, tenant_id)
        # Started after the subscribe wait of the join, so the deadline never runs out while the join waits
        assigns = Map.put(assigns, :pg_changes_backstop_ref, start_pg_changes_backstop(pg_change_params))
        {:ok, state, assign(socket, assigns)}
      else
        error -> {:join_failed, error, socket}
      end
    else
      # The socket goes with the error because it holds the join's access token, which the log line reads
      error -> {:join_failed, error, socket}
    end
  end

  @impl true
  def handle_info({:replay, messages}, socket) do
    for message <- messages do
      meta = %{"replayed" => true, "id" => message.id}
      replay(message, meta, socket)
    end

    {:noreply, socket}
  end

  # Live messages that arrived while the replay was read. They come after the replay, and the fastlane
  # sender skips the ones that were replayed.
  def handle_info({:held_messages, messages}, socket) do
    Enum.each(messages, &deliver_held_message(&1, socket))
    {:noreply, socket}
  end

  def handle_info({:held_message, message}, socket) do
    deliver_held_message(message, socket)
    {:noreply, socket}
  end

  # FastlaneSender sends this when the events rate counter is not running on this node.
  # The counter only counts, so the socket assigns hold all it needs.
  def handle_info(:ensure_rate_counter, socket) do
    socket.assigns |> Realtime.Telemetry.tenant_metadata() |> Tenants.events_per_second_rate() |> RateCounter.get()
    {:noreply, socket}
  end

  def handle_info(%{event: @postgres_cdc_down}, socket) do
    %{assigns: %{pg_sub_ref: pg_sub_ref}} = socket
    Helpers.cancel_timer(pg_sub_ref)
    pg_sub_ref = postgres_subscribe()

    {:noreply, assign(socket, %{pg_sub_ref: pg_sub_ref})}
  end

  def handle_info(:notify_replication_ready, %{assigns: %{replication_ready_notified?: true}} = socket) do
    {:noreply, socket}
  end

  def handle_info(:notify_replication_ready, socket) do
    %{assigns: %{tenant: tenant_id, channel_name: channel_name, replication_ready_deadline: deadline}} = socket

    cond do
      match?({:ok, _replication_conn}, Connect.replication_status(tenant_id)) ->
        push_system_message("system", socket, "ok", "Replication connection established", channel_name)
        {:noreply, assign(socket, :replication_ready_notified?, true)}

      System.monotonic_time(:millisecond) >= deadline ->
        shutdown_response(socket, "Replication connection was not established in time")

      true ->
        Process.send_after(self(), :notify_replication_ready, @replication_ready_check_interval)
        {:noreply, socket}
    end
  end

  def handle_info(
        %{event: "broadcast"},
        %{assigns: %{policies: %Policies{broadcast: %BroadcastPolicies{read: false}}}} = socket
      ) do
    Logger.warning("Broadcast message ignored")
    {:noreply, socket}
  end

  def handle_info(%{event: type, payload: payload} = msg, socket) do
    count(socket)
    maybe_log_info(socket, msg)
    push(socket, type, payload)
    {:noreply, socket}
  end

  def handle_info(:postgres_changes_subscribed, %{assigns: %{channel_name: channel_name}} = socket) do
    {:noreply, push_postgres_changes_subscribed(socket, channel_name)}
  end

  # No push decided the outcome of the subscribe in time, for example while the CDC manager is not ready
  def handle_info(:pg_changes_backstop, socket) do
    error = {:error, :postgres_subscribe_timeout, postgres_changes_wait_max_timeout()}
    {:noreply, record_postgres_changes(socket, ErrorCatalog.lookup(error))}
  end

  def handle_info(:postgres_subscribe, %{assigns: %{channel_name: channel_name}} = socket) do
    %{assigns: %{tenant: tenant_id, pg_sub_ref: pg_sub_ref, pg_change_params: pg_change_params}} = socket

    Helpers.cancel_timer(pg_sub_ref)

    %Tenant{} = tenant = Cache.get_tenant_by_external_id(tenant_id)

    case postgres_subscribe_attempt(tenant, pg_change_params) do
      {:ok, _response} ->
        socket = push_postgres_changes_subscribed(socket, channel_name)
        {:noreply, assign(socket, :pg_sub_ref, nil)}

      error ->
        handle_postgres_subscribe_error(socket, error)
    end
  rescue
    error -> handle_postgres_subscribe_error(socket, {:error, :postgres_subscribe_exception, error})
  end

  def handle_info(:apply_pending_access_token, socket), do: apply_pending_access_token(socket)

  # Apply the pending token if confirm_token fires first, instead of validating the old one
  def handle_info(:confirm_token, %{assigns: %{pending_access_token: pending}} = socket) when is_binary(pending) do
    apply_pending_access_token(socket)
  end

  def handle_info(:confirm_token, %{assigns: %{pg_change_params: pg_change_params}} = socket) do
    case confirm_token(socket) do
      {:ok, claims, confirm_token_ref} ->
        pg_change_params = Enum.map(pg_change_params, &Map.put(&1, :claims, claims))
        {:noreply, assign(socket, %{confirm_token_ref: confirm_token_ref, pg_change_params: pg_change_params})}

      error ->
        client_error = ErrorCatalog.lookup(error)
        if TokenRecheckErrors.log?(client_error), do: log_client_error(socket, client_error)
        shutdown_response(socket, client_error.message)
    end
  end

  def handle_info(:sync_presence, %{assigns: %{presence_enabled?: true}} = socket) do
    {:ok, socket} = PresenceHandler.sync(socket)
    {:noreply, socket}
  end

  def handle_info(:sync_presence, socket), do: {:noreply, socket}

  # presence_diff for a socket whose presence.read was not authorized at join (presence disabled
  # then) is routed here by the dispatcher instead of fastlaned. Deliver it only if this socket is
  # authorized for presence.read (authorized on-demand when presence was auto-enabled via track),
  # otherwise drop it.
  def handle_info(
        {:authorize_presence_diff, %Phoenix.Socket.Broadcast{} = msg},
        %{assigns: %{tenant: tenant_id}} = socket
      )
      when PresenceHandler.can_read_presence?(socket) do
    context = Realtime.Presence.Metrics.context(tenant_id, :channel)
    {msg, envelopes} = Realtime.Presence.Metrics.strip_diff(msg)

    push(socket, "presence_diff", msg.payload)
    GenCounter.add(Tenants.presence_events_per_second_key(tenant_id))

    Realtime.Presence.Metrics.record(envelopes, context)

    {:noreply, socket}
  end

  def handle_info({:authorize_presence_diff, _msg}, socket) do
    {:noreply, socket}
  end

  def handle_info({{:persisted, ref}, result}, socket) do
    BroadcastHandler.handle_persisted(ref, result, socket)
  end

  def handle_info({:persist_timeout, ref}, socket) do
    BroadcastHandler.handle_persisted(ref, {:error, :persistence_timeout}, socket)
  end

  def handle_info(:report_persist_rate_limited, socket) do
    BroadcastHandler.report_rate_limited(socket)
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_in("broadcast", payload, %{assigns: %{tenant: tenant_id}} = socket) do
    with :ok <- BroadcastHandler.limit_socket(socket),
         {:ok, socket} <- BroadcastHandler.handle(payload, socket) do
      RequestMetrics.record(:broadcast, :ws, tenant_id, :success)
      if socket.assigns.ack_broadcast, do: {:reply, :ok, socket}, else: {:noreply, socket}
    else
      {:deferred, socket} ->
        {:noreply, socket}

      {:error, error, socket} ->
        client_error = ErrorCatalog.lookup(error)
        log_client_error(socket, BroadcastErrors.log_as(client_error))
        RequestMetrics.record(:broadcast, :ws, tenant_id, client_error)

        case BroadcastErrors.response(client_error) do
          {:shutdown, message} -> shutdown_response(socket, message)
          {:reply, reply} when socket.assigns.ack_broadcast -> {:reply, reply, socket}
          _ -> {:noreply, socket}
        end
    end
  catch
    class, reason ->
      RequestMetrics.record(:broadcast, :ws, tenant_id, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  def handle_in("presence", payload, %{assigns: %{tenant: tenant_id}} = socket) do
    case PresenceHandler.handle(payload, socket) do
      {:ok, socket, sync_needed} ->
        if sync_needed == :resync, do: send(self(), :sync_presence)

        RequestMetrics.record(:presence, :ws, tenant_id, :success)

        {:reply, :ok, socket}

      {:error, error, socket} ->
        client_error = ErrorCatalog.lookup(error)
        log_client_error(socket, PresenceErrors.log_as(client_error))

        RequestMetrics.record(:presence, :ws, tenant_id, client_error)

        case PresenceErrors.response(client_error) do
          {:shutdown, message} -> shutdown_response(socket, message)
          {:reply, reply} -> {:reply, reply, socket}
        end
    end
  catch
    class, reason ->
      RequestMetrics.record(:presence, :ws, tenant_id, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  def handle_in("access_token", %{"access_token" => "sb_" <> _}, socket), do: {:noreply, socket}

  def handle_in("access_token", %{"access_token" => refresh_token}, %{assigns: %{access_token: access_token}} = socket)
      when refresh_token == access_token do
    {:noreply, socket}
  end

  def handle_in("access_token", %{"access_token" => nil}, socket), do: {:noreply, socket}

  # Already held for the current window, nothing new to verify
  def handle_in(
        "access_token",
        %{"access_token" => refresh_token},
        %{assigns: %{pending_access_token: pending}} = socket
      )
      when refresh_token == pending do
    {:noreply, socket}
  end

  def handle_in("access_token", %{"access_token" => refresh_token}, socket) when is_binary(refresh_token) do
    %{assigns: %{access_token_verified_at: verified_at}} = socket
    throttle_ms = access_token_throttle_ms()
    now = now()

    # First refresh of the channel, or the window has closed
    if is_nil(verified_at) or now - verified_at >= throttle_ms do
      apply_access_token(socket, refresh_token, now)
    else
      {:noreply, hold_access_token(socket, refresh_token, throttle_ms - (now - verified_at))}
    end
  end

  def handle_in(type, payload, socket) do
    count(socket)

    # Log info here so that bad messages from clients won't flood Logflare
    # Can subscribe to a Channel with `log_level` `info` to see these messages
    message = "Unexpected message from client of type `#{type}` with payload: #{inspect(payload)}"
    Logger.info(message)

    {:noreply, socket}
  end

  # Validate and update token later.
  defp hold_access_token(%{assigns: %{pending_access_token: nil}} = socket, refresh_token, remaining_ms) do
    log_warning(socket, "AccessTokenRefreshThrottled", "Token refresh throttled, applying in #{remaining_ms}ms")
    Process.send_after(self(), :apply_pending_access_token, remaining_ms)
    assign(socket, :pending_access_token, refresh_token)
  end

  defp hold_access_token(socket, refresh_token, _remaining_ms), do: assign(socket, :pending_access_token, refresh_token)

  defp apply_pending_access_token(%{assigns: %{pending_access_token: nil}} = socket), do: {:noreply, socket}

  defp apply_pending_access_token(%{assigns: %{pending_access_token: token}} = socket) do
    apply_access_token(socket, token, now())
  end

  # A held refresh records its outcome here too, when the channel applies it
  defp apply_access_token(%{assigns: %{tenant: tenant_id}} = socket, refresh_token, now) do
    %{
      assigns: %{
        pg_sub_ref: pg_sub_ref,
        channel_name: channel_name,
        pg_change_params: pg_change_params
      }
    } = socket

    # Keep track of the policies evaluated with the previous token so we can detect revoked permissions
    previous_policies = socket.assigns.policies

    socket =
      assign(socket, %{
        access_token: refresh_token,
        policies: nil,
        access_token_verified_at: now,
        pending_access_token: nil
      })

    with {:ok, claims, confirm_token_ref} <- confirm_token(socket),
         socket = assign_authorization_context(socket, channel_name, claims),
         {:ok, db_conn} <- Connect.lookup_or_start_connection(tenant_id),
         {:ok, socket} <- maybe_assign_policies(channel_name, db_conn, socket),
         :ok <- check_read_permissions_revoked(previous_policies, socket.assigns.policies) do
      socket = maybe_resubscribe_fastlane(socket)
      maybe_sync_presence(previous_policies, socket)

      Helpers.cancel_timer(pg_sub_ref)
      pg_change_params = Enum.map(pg_change_params, &Map.put(&1, :claims, claims))

      pg_sub_ref =
        case pg_change_params do
          [_ | _] -> postgres_subscribe()
          _ -> nil
        end

      assigns = %{
        pg_sub_ref: pg_sub_ref,
        confirm_token_ref: confirm_token_ref,
        pg_change_params: pg_change_params
      }

      RequestMetrics.record(:access_token, :ws, tenant_id, :success)
      {:noreply, assign(socket, assigns)}
    else
      error ->
        client_error = ErrorCatalog.lookup(error)
        if AccessTokenErrors.log?(client_error), do: log_client_error(socket, client_error)
        RequestMetrics.record(:access_token, :ws, tenant_id, client_error)
        shutdown_response(socket, AccessTokenErrors.message(client_error, channel_name))
    end
  catch
    class, reason ->
      RequestMetrics.record(:access_token, :ws, tenant_id, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  @impl true
  def terminate(reason, _socket) do
    Logger.debug("Channel terminated with reason: #{inspect(reason)}")
    :telemetry.execute([:prom_ex, :plugin, :realtime, :disconnected], %{})
    :ok
  end

  defp postgres_subscribe(min \\ 1, max \\ 3) do
    Process.send_after(self(), :postgres_subscribe, backoff(min, max))
  end

  defp backoff(min, max) do
    {wait, _} = Backoff.backoff(%Backoff{type: :rand, min: min * 1000, max: max * 1000})
    wait
  end

  # The flag is read on every join so switching it off takes effect without sockets reconnecting
  defp limit_node_joins(tenant) do
    if FeatureFlags.enabled?(@node_join_budget_flag, tenant.external_id) and NodeJoinBudget.take(tenant) == :error do
      {:error, :too_many_node_joins}
    else
      :ok
    end
  end

  defp count_join(tenant) do
    :telemetry.execute([:realtime, :channel, :joins], %{count: 1}, Realtime.Telemetry.tenant_metadata(tenant))
  end

  # channels_count is the number of channels the transport already holds, set by UserSocket
  def limit_channels(tenant, %{assigns: %{channels_count: count}} = socket) do
    cond do
      count >= tenant.max_channels_per_client ->
        {:error, :too_many_channels}

      count + 1 == tenant.max_channels_per_client ->
        log_error(socket, "ChannelRateLimitReached", "Too many channels")
        :ok

      true ->
        :ok
    end
  end

  # Started as early as possible in join/3 (before the `with` chain) so the
  # RPC Muster.join/3 may need to make overlaps with the rest of the join
  # (DB connect, auth checks, ...) instead of adding pure tail latency.
  # Plain Task.async/1 (no shared Task.Supervisor) avoids serializing a join
  # storm through one process; the try/rescue/catch inside guarantees the
  # task always returns a plain term instead of exiting abnormally, so its
  # link to this process can never propagate a crash back to the channel.
  defp maybe_start_muster_join(tenant_id, transport_pid) do
    scope = Application.get_env(:realtime, :muster_scope)

    unless Muster.local_member?(scope, tenant_id, transport_pid) do
      Task.async(fn ->
        try do
          Muster.join(scope, tenant_id, transport_pid)
        rescue
          e -> {:error, Exception.message(e)}
        catch
          :exit, reason -> {:error, reason}
        end
      end)
    end
  end

  defp await_muster_join(nil), do: :ok

  # Bounds how long a channel join waits on the Muster registration started by
  # maybe_start_muster_join/2, so the client is only told "joined" once Muster
  # membership has actually landed (avoiding a window where an early broadcast
  # fanned out through Muster would miss this pid) - except in the rare case
  # the join is genuinely slow, where we cut our losses instead of blocking
  # the reply on Muster's own much larger worst-case timeout (its internal
  # :claim_call_timeout ceiling is 60s).
  @muster_join_await_ms 4_000

  defp await_muster_join(task) do
    case Task.yield(task, @muster_join_await_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, :ok} -> :ok
      {:ok, {:error, reason}} -> {:error, {:muster_join, reason}}
      {:exit, reason} -> {:error, {:muster_join, reason}}
      nil -> {:error, {:muster_join_timeout, @muster_join_await_ms}}
    end
  end

  defp limit_max_users(tenant, transport_pid) do
    if !UsersCounter.already_counted?(transport_pid, tenant.external_id) and
         UsersCounter.tenant_users(tenant.external_id) >= tenant.max_concurrent_users do
      {:error, :too_many_connections}
    else
      :ok
    end
  end

  defp access_token_throttle_ms, do: Application.fetch_env!(:realtime, :access_token_throttle_ms)

  defp now, do: System.monotonic_time(:millisecond)

  defp count(%{assigns: %{tenant: tenant_id}}), do: GenCounter.add(Tenants.events_per_second_key(tenant_id))

  defp assign_access_token(%{assigns: %{tenant_token: tenant_token}} = socket, params) do
    access_token = Map.get(params, "access_token") || Map.get(params, "user_token")

    case access_token do
      "sb_" <> _ -> assign(socket, :access_token, tenant_token)
      _ -> handle_access_token(socket, params)
    end
  end

  defp handle_access_token(%{assigns: %{tenant_token: _tenant_token}} = socket, %{"user_token" => user_token})
       when is_binary(user_token) do
    assign(socket, :access_token, user_token)
  end

  defp handle_access_token(%{assigns: %{tenant_token: _tenant_token}} = socket, %{"access_token" => access_token})
       when is_binary(access_token) do
    assign(socket, :access_token, access_token)
  end

  defp handle_access_token(%{assigns: %{tenant_token: tenant_token}} = socket, _params) when is_binary(tenant_token) do
    assign(socket, :access_token, tenant_token)
  end

  # Only place cached policies get re-evaluated (access_token refresh) or the socket gets
  # disconnected (JWT expiry). Keep client JWT expiry short: see
  # https://supabase.com/docs/guides/realtime/authorization#updating-rls-policies
  defp confirm_token(%{assigns: assigns}) do
    %{jwt_secret: jwt_secret, access_token: access_token, tenant: tenant_id} = assigns

    jwt_jwks = Map.get(assigns, :jwt_jwks)

    with jwt_secret_dec <- Tenant.decrypt_jwt_secret(jwt_secret),
         {:ok, %{"exp" => exp} = claims} when is_integer(exp) <-
           ChannelsAuthorization.authorize_conn(access_token, jwt_secret_dec, jwt_jwks, tenant_id),
         exp_diff when exp_diff > 0 <- exp - Joken.current_time() do
      if ref = assigns[:confirm_token_ref], do: Helpers.cancel_timer(ref)

      interval = min(@confirm_token_ms_max_interval, exp_diff * 1000)
      ref = Process.send_after(self(), :confirm_token, interval)

      {:ok, claims, ref}
    else
      {:error, :token_malformed} ->
        {:error, :token_malformed, "The token provided is not a valid JWT"}

      {:error, error} ->
        {:error, error}

      {:error, error, message} ->
        {:error, error, message}

      e ->
        {:error, e}
    end
  end

  defp shutdown_response(socket, message) when is_binary(message) do
    %{assigns: %{channel_name: channel_name}} = socket
    push_system_message("system", socket, "error", message, channel_name)
    maybe_log_warning(socket, "ChannelShutdown", message)
    {:stop, :normal, socket}
  end

  defp replication_ready_timeout do
    Application.fetch_env!(:realtime, :replication_ready_timeout)
  end

  defp push_system_message(extension, socket, status, message, channel_name) do
    push(socket, "system", %{
      extension: extension,
      status: status,
      message: message,
      channel: channel_name
    })
  end

  defp new_api?(%{"config" => _}), do: true
  defp new_api?(_), do: false

  defp pg_change_params(true, params, channel_pid, claims, _) do
    case get_in(params, ["config", "postgres_changes"]) do
      [_ | _] = params_list ->
        params_list
        |> Enum.reject(&is_nil/1)
        |> Enum.map(fn params ->
          %{
            id: UUID.uuid1(),
            channel_pid: channel_pid,
            claims: claims,
            params: params
          }
        end)

      _ ->
        []
    end
  end

  defp pg_change_params(false, _, channel_pid, claims, sub_topic) do
    params =
      case String.split(sub_topic, ":", parts: 3) do
        [schema, table, filter] -> %{"schema" => schema, "table" => table, "filter" => filter}
        [schema, table] -> %{"schema" => schema, "table" => table}
        [schema] -> %{"schema" => schema}
      end

    [
      %{
        id: UUID.uuid1(),
        channel_pid: channel_pid,
        claims: claims,
        params: params
      }
    ]
  end

  defp postgres_cdc_subscribe(_tenant, %{pg_change_params: []}), do: []

  defp postgres_cdc_subscribe(tenant, opts) do
    %{
      is_new_api: is_new_api,
      pg_change_params: pg_change_params,
      transport_pid: transport_pid,
      serializer: serializer,
      topic: topic
    } = opts

    ids =
      Enum.map(pg_change_params, fn %{id: id, params: params} ->
        {UUID.string_to_binary!(id), :erlang.phash2(params)}
      end)

    subscription_metadata =
      {:subscriber_fastlane, transport_pid, serializer, ids, topic, is_new_api}

    metadata = [metadata: subscription_metadata]

    {:ok, module} = PostgresCdc.driver(tenant.postgres_cdc_default)
    PostgresCdc.subscribe(module, pg_change_params, tenant.external_id, metadata)

    pg_change_params
  end

  @spec postgres_subscribe_attempt(Tenant.t(), list()) ::
          {:ok, term()}
          | {:error,
             :postgres_subscribe_cdc_not_ready | :postgres_subscribe_invalid_params | :postgres_subscribe_failed,
             term()}
  defp postgres_subscribe_attempt(%Tenant{external_id: tenant_id} = tenant, pg_change_params) do
    {:ok, module} = PostgresCdc.driver(tenant.postgres_cdc_default)
    settings = PostgresCdc.filter_settings(tenant.postgres_cdc_default, tenant.extensions)
    args = %{"region" => settings["region"], "id" => tenant_id}

    with {:ok, connection} <- PostgresCdc.connect(module, args),
         {:ok, response} <- PostgresCdc.after_connect(module, connection, settings, pg_change_params, tenant_id) do
      {:ok, response}
    else
      nil ->
        {:error, :postgres_subscribe_cdc_not_ready, pg_change_params}

      {:error, {reason, error}} when reason in @postgres_subscribe_fatal_reasons ->
        {:error, :postgres_subscribe_invalid_params, error}

      {:error, error} ->
        {:error, :postgres_subscribe_failed, error}

      error ->
        {:error, :postgres_subscribe_failed, error}
    end
  end

  defp start_postgres_subscribe(_socket, _join, _tenant, []), do: :ok

  defp start_postgres_subscribe(socket, join, tenant, pg_change_params) do
    case Join.postgres_changes_wait_timeout(join) do
      nil ->
        send(self(), :postgres_subscribe)
        :ok

      timeout ->
        wait = %{
          tenant: tenant,
          pg_change_params: pg_change_params,
          timeout: timeout,
          deadline: System.monotonic_time(:millisecond) + timeout,
          backoff:
            Backoff.new(
              backoff_min: @postgres_subscribe_backoff_min,
              backoff_max: @postgres_subscribe_backoff_max,
              backoff_type: :rand_exp
            )
        }

        # The join reply shows the subscribe error to the client, so the subscribe records it as well as the join.
        # A success records when the channel pushes it.
        with {:error, _, _} = error <- await_postgres_subscribe(socket, wait) do
          RequestMetrics.record(:postgres_changes, :ws, socket.assigns.tenant, ErrorCatalog.lookup(error))
          error
        end
    end
  end

  defp await_postgres_subscribe(socket, %{tenant: tenant, pg_change_params: pg_change_params} = wait) do
    case postgres_subscribe_attempt(tenant, pg_change_params) do
      {:ok, _response} ->
        send(self(), :postgres_changes_subscribed)
        :ok

      {:error, :postgres_subscribe_cdc_not_ready, _} ->
        sleep_and_retry_postgres_subscribe(socket, wait)

      {:error, :postgres_subscribe_invalid_params, _} = error ->
        error

      {:error, :postgres_subscribe_failed, _} = error ->
        log_client_error(socket, ErrorCatalog.lookup(error))
        sleep_and_retry_postgres_subscribe(socket, wait)
    end
  end

  defp sleep_and_retry_postgres_subscribe(socket, %{deadline: deadline, backoff: backoff, timeout: timeout} = wait) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 ->
        {interval, backoff} = Backoff.backoff(backoff)
        Process.sleep(min(interval, remaining))
        await_postgres_subscribe(socket, %{wait | backoff: backoff})

      _ ->
        {:error, :postgres_subscribe_timeout, timeout}
    end
  end

  defp push_postgres_changes_subscribed(socket, channel_name) do
    message = "Subscribed to PostgreSQL"
    maybe_log_info(socket, message)
    push_system_message("postgres_changes", socket, "ok", message, channel_name)
    record_postgres_changes(socket, :success)
  end

  # The first postgres_changes push that the client sees decides the outcome of the subscribe. The backstop records
  # a timeout when no push comes before the deadline, because the CDC retries push nothing.
  defp start_pg_changes_backstop([]), do: nil

  defp start_pg_changes_backstop(_pg_change_params),
    do: Process.send_after(self(), :pg_changes_backstop, postgres_changes_wait_max_timeout())

  # A nil backstop means the outcome is recorded, so a later push records nothing
  defp record_postgres_changes(%{assigns: %{pg_changes_backstop_ref: nil}} = socket, _outcome), do: socket

  defp record_postgres_changes(%{assigns: %{pg_changes_backstop_ref: ref, tenant: tenant_id}} = socket, outcome) do
    Helpers.cancel_timer(ref)
    RequestMetrics.record(:postgres_changes, :ws, tenant_id, outcome)
    assign(socket, :pg_changes_backstop_ref, nil)
  end

  defp postgres_changes_wait_max_timeout, do: Application.fetch_env!(:realtime, :postgres_changes_wait_max_timeout)

  defp add_id_to_postgres_changes(pg_change_params) do
    Enum.map(pg_change_params, fn %{params: params} ->
      id = :erlang.phash2(params)
      Map.put(params, :id, id)
    end)
  end

  defp assign_authorization_context(socket, topic, claims) do
    authorization_context =
      Authorization.build_authorization_params(%{
        tenant_id: socket.assigns.tenant,
        tenant_region: Map.get(socket.assigns, :tenant_region),
        topic: topic,
        headers: Map.get(socket.assigns, :headers, []),
        claims: claims,
        role: claims["role"],
        sub: claims["sub"]
      })

    assign(socket, :authorization_context, authorization_context)
  end

  # Result is cached in assigns.policies for the JWT's or socket's life time (whichever comes first).
  # We recommend short-lived JWTs to force re-evaluation.
  # See https://supabase.com/docs/guides/realtime/authorization#updating-rls-policies
  defp maybe_assign_policies(topic, db_conn, %{assigns: %{private?: true}} = socket)
       when not is_nil(topic) do
    authorization_context = socket.assigns.authorization_context
    policies = socket.assigns.policies || %Policies{}
    presence_enabled? = socket.assigns.presence_enabled?

    with {:ok, policies} <-
           Authorization.get_read_authorizations(policies, db_conn, authorization_context,
             presence_enabled?: presence_enabled?
           ) do
      socket = assign(socket, :policies, policies)

      %Policies{broadcast: %{read: broadcast_read?}, presence: %{read: presence_read?}} = socket.assigns.policies

      if broadcast_read? || presence_read?,
        do: {:ok, socket},
        else: {:error, :unauthorized, "You do not have permissions to read from this Channel topic: #{topic}"}
    else
      {:error, :increase_connection_pool} ->
        {:error, :increase_connection_pool}

      {:error, :rls_policy_error, error} ->
        log_error(socket, "RlsPolicyError", error)

        {:error, :unauthorized, "You do not have permissions to read from this Channel topic: #{topic}"}

      {:error, %_{} = error} ->
        {:error, :unable_to_set_policies, error}

      other ->
        other
    end
  end

  defp maybe_assign_policies(_, _, socket), do: {:ok, assign(socket, policies: nil)}

  # presence.read gate carried in the fastlane metadata so the dispatcher can withhold
  # presence_diff from members denied presence.read:
  #   * public channel (no policies) -> true (no presence authorization, always receive diffs)
  #   * private + presence enabled at join -> the authorized presence.read value (true/false)
  #   * private + presence not enabled -> nil (read not evaluated yet). The dispatcher routes
  #     these diffs to the channel process (handle_info) instead of fastlaning, where presence.read
  #     is consulted at delivery time (it is authorized on-demand when presence is auto-enabled via
  #     a track message - see PresenceHandler).
  defp fastlane_sender(socket, replayed_message_ids) do
    %{assigns: %{tenant: tenant_id, log_level: log_level, policies: policies}} = socket

    FastlaneSender.sender(
      socket.transport_pid,
      socket.serializer,
      socket.topic,
      log_level,
      tenant_id,
      replayed_message_ids,
      if(policies, do: policies.presence.read, else: true),
      if(policies, do: policies.broadcast.read, else: true)
    )
  end

  defp maybe_resubscribe_fastlane(socket) do
    %{assigns: %{fastlane_sender: current, tenant: tenant_id, tenant_topic: tenant_topic}} = socket

    case fastlane_sender(socket, socket.assigns.replayed_message_ids) do
      ^current ->
        socket

      updated ->
        for pubsub_topic <- [tenant_topic, "realtime:operations:" <> tenant_id] do
          RealtimeWeb.Endpoint.unsubscribe(pubsub_topic)
          RealtimeWeb.Endpoint.subscribe(pubsub_topic, sender: updated)
        end

        assign(socket, :fastlane_sender, updated)
    end
  end

  defp can_replay?(%{"broadcast" => %{"replay" => _}}, topic, %{
         assigns: %{policies: %Policies{broadcast: %BroadcastPolicies{read: false}}}
       }),
       do: {:error, :unauthorized, "You do not have permissions to read from this Channel topic: #{topic}"}

  defp can_replay?(_config, _topic, _socket), do: :ok

  # Detects read permissions that were granted under the previous token but are no longer allowed
  # after re-evaluating the policies with the new token. When that happens we disconnect the channel.
  defp check_read_permissions_revoked(%Policies{} = previous, %Policies{} = current) do
    if read_revoked?(previous.broadcast.read, current.broadcast.read) or
         read_revoked?(previous.presence.read, current.presence.read),
       do: {:error, :read_permissions_revoked},
       else: :ok
  end

  defp check_read_permissions_revoked(_previous, _current), do: :ok

  defp read_revoked?(true, false), do: true
  defp read_revoked?(_previous, _current), do: false

  # A client denied presence.read got no presence_state when it joined. Once a new token grants
  # presence.read, the fastlane sends it presence_diff, so it also needs the current presence_state.
  defp maybe_sync_presence(%Policies{presence: %{read: true}}, _socket), do: :ok

  defp maybe_sync_presence(_previous, %{
         assigns: %{presence_enabled?: true, policies: %Policies{presence: %{read: true}}}
       }),
       do: send(self(), :sync_presence)

  defp maybe_sync_presence(_previous, _socket), do: :ok

  # The presence key is client-controlled and can be megabytes long, so it never goes to the logs.
  defp redact_presence_key(%{"config" => %{"presence" => %{"key" => _} = presence} = config} = params) do
    %{params | "config" => %{config | "presence" => %{presence | "key" => "<redacted>"}}}
  end

  defp redact_presence_key(params), do: params

  defp only_private?(tenant, %{assigns: %{private?: private?}}) do
    if tenant.private_only and !private? do
      {:error, :private_only}
    else
      :ok
    end
  end

  defp maybe_replay_messages(
         %{"broadcast" => %{"replay" => _}},
         _sub_topic,
         _db_conn,
         _tenant_metadata,
         false = _private?
       ) do
    {:error, :invalid_replay_channel}
  end

  defp maybe_replay_messages(
         %{"broadcast" => %{"replay" => replay_params}},
         sub_topic,
         db_conn,
         tenant_metadata,
         true = _private?
       )
       when is_map(replay_params) do
    replay_defaults = %Replay{}

    with {:ok, messages, message_ids} <-
           Realtime.Messages.replay(
             db_conn,
             tenant_metadata,
             sub_topic,
             replay_params["since"] || replay_defaults.since,
             replay_params["limit"] || replay_defaults.limit
           ) do
      # Send to self because we can't write to the socket before finishing the join process
      send(self(), {:replay, messages})
      {:ok, message_ids}
    end
  end

  defp maybe_replay_messages(_, _, _, _, _), do: {:ok, MapSet.new()}

  # A channel that joins with replay subscribes before the replay is read, so a message sent meanwhile is
  # either replayed or delivered live. Until the fastlane subscription replaces this one, live messages go
  # to this process. The fastlane subscription is added before this one is removed, so a message sent in
  # between can arrive twice, but none is missed.
  defp hold_live_messages(%{"broadcast" => %{"replay" => _}}, pubsub_topics) do
    for pubsub_topic <- pubsub_topics do
      RealtimeWeb.Endpoint.subscribe(pubsub_topic, sender: ReplayHoldSender.sender())
    end

    true
  end

  defp hold_live_messages(_config, _pubsub_topics), do: false

  defp receive_held_messages(messages) do
    receive do
      {:held_message, message} -> receive_held_messages([message | messages])
    after
      0 -> Enum.reverse(messages)
    end
  end

  defp deliver_held_message(message, %{assigns: %{fastlane_sender: {sender, metadata}}}) do
    sender.finalize(sender.send(self(), metadata, message, nil))
  end

  # V1 sockets are unable to represent binary payloads
  defp replay(%Message{binary_payload: binary_payload}, _meta, %{serializer: Phoenix.Socket.V1.JSONSerializer})
       when is_binary(binary_payload) do
    :ok
  end

  defp replay(%Message{binary_payload: binary_payload, event: event}, meta, socket) when is_binary(binary_payload) do
    push(socket, "broadcast", {event, :binary, binary_payload, meta})
  end

  defp replay(%Message{} = message, meta, socket) do
    payload = %{"payload" => message.payload, "event" => message.event, "type" => "broadcast", "meta" => meta}
    push(socket, "broadcast", payload)
  end

  defp max_heap_size, do: :persistent_term.get({RealtimeWeb.UserSocket, :websocket_max_heap_size})
  defp fullsweep_after, do: :persistent_term.get({RealtimeWeb.UserSocket, :websocket_fullsweep_after})

  # Waits for the backoff before the reply, so a client that retries at once does not retry in a tight loop
  defp fail_join(socket, error) do
    client_error = ErrorCatalog.lookup(error)

    if JoinErrors.disconnect?(client_error),
      do: send(socket.transport_pid, %Phoenix.Socket.Broadcast{event: "disconnect"})

    if JoinErrors.log?(client_error), do: log_client_error(socket, client_error)
    RequestMetrics.record(:join, :ws, socket.assigns.tenant, client_error)
    Process.sleep(channel_error_backoff_ms())
    JoinErrors.reply(client_error)
  end

  defp channel_error_backoff_ms, do: :persistent_term.get({__MODULE__, :channel_error_backoff_ms})

  # Logs the error, pushes it to the client and subscribes again unless the error is permanent
  defp handle_postgres_subscribe_error(%{assigns: %{channel_name: channel_name}} = socket, error) do
    client_error = ErrorCatalog.lookup(error)
    log_client_error(socket, client_error)

    socket =
      if PostgresChangesErrors.push?(client_error) do
        push_system_message("postgres_changes", socket, "error", client_error.message, channel_name)
        record_postgres_changes(socket, client_error)
      else
        socket
      end

    pg_sub_ref =
      case PostgresChangesErrors.retry_after(client_error) do
        {min, max} -> postgres_subscribe(min, max)
        nil -> nil
      end

    {:noreply, assign(socket, :pg_sub_ref, pg_sub_ref)}
  end
end
