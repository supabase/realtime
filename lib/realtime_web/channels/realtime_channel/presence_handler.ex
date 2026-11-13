defmodule RealtimeWeb.RealtimeChannel.PresenceHandler do
  @moduledoc """
  Handles the Presence feature for Realtime.

  This module provides functions for all client facing entry points into
  Realtime's Presence feature. These entry points include:

  * Joining - When a channel joins, at this point it may or may not be part of
              a presence topic depending on its join config.
  * Syncing - using the `sync/1` function. This will send the full state of the
              presence topic back to the client socket, assuming they have access to it.
  * Tracking and Untracking - via `handle/2`, this will add, update, or remove the client's
              presence state from the topic.

  All presence tracking uses `RealtimeWeb.Presence`, which is Realtime's instantiation of
  `Phoenix.Presence`.
  """
  import Phoenix.Socket, only: [assign: 3]
  import Phoenix.Channel, only: [push: 3]

  alias Phoenix.Socket
  alias Realtime.Api.Tenant
  alias Realtime.GenCounter
  alias Realtime.Presence.Metrics
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.Authorization
  alias Realtime.TokenBucket
  alias RealtimeWeb.Channels.Payloads
  alias Realtime.Presence
  alias RealtimeWeb.RealtimeChannel.Logging

  defguard is_private?(socket) when socket.assigns.private?

  defguard can_read_presence?(socket) when is_private?(socket) and socket.assigns.policies.presence.read

  defguard can_write_presence?(socket) when is_private?(socket) and socket.assigns.policies.presence.write

  @doc """
  Computes join-time presence assigns.

  These assigns must be available before authorization policies are evaluated.
  Must be called before `RealtimeChannel`'s `maybe_assign_policies/3`.
  """
  @spec join(Payloads.Join.t(), Tenant.t()) :: %{presence_enabled?: boolean(), presence_key: term()}
  def join(join, tenant) do
    presence_enabled? = Payloads.Join.presence_enabled?(join) || tenant.presence_enabled

    %{
      presence_enabled?: presence_enabled?,
      presence_key: Payloads.Join.presence_key(join)
    }
  end

  @doc """
  Computes presence rate-limiting assigns.

  Only call this once a join has fully succeeded, otherwise we unnecessarily create a RateCounter.

  `presence_client_bucket` limits the presence messages of this channel. It is a `Realtime.TokenBucket` that holds
  `max_calls` messages and refills them over `window_ms`, one message every `window_ms / max_calls`. The tenant's
  `max_client_presence_events_per_window` and `client_presence_window_ms` override the `:client_presence_rate_limit`
  environment defaults. The values are read here, so a changed tenant applies to channels that join afterwards.
  """
  @spec join_rate_limits(Tenant.t()) :: %{
          presence_rate_counter: RateCounter.Args.t(),
          presence_client_bucket: TokenBucket.t()
        }
  def join_rate_limits(tenant) do
    config = Application.get_env(:realtime, :client_presence_rate_limit, max_calls: 5, window_ms: 30_000)
    rate_counter = Tenants.presence_events_per_second_rate(tenant)
    max_calls = positive_integer_or(tenant.max_client_presence_events_per_window, config[:max_calls])
    window_ms = positive_integer_or(tenant.client_presence_window_ms, config[:window_ms])

    RateCounter.new(rate_counter)

    %{
      presence_rate_counter: rate_counter,
      presence_client_bucket: TokenBucket.per_window(max_calls, window_ms, :millisecond)
    }
  end

  @doc """
  Stamps the join-latency timer on the socket, for the sync about to be queued via
  `:sync_presence`.

  Call this right where that message is sent, not at the top of join/3, so the timer excludes
  DB connection setup, RLS auth, and message replay - none of which are presence work, and some
  of which can run for many seconds and would otherwise swamp the signal this metric exists to
  measure.
  """
  @spec stamp_join_started_at(Socket.t()) :: Socket.t()
  def stamp_join_started_at(socket), do: assign(socket, :presence_join_started_at, System.monotonic_time())

  @doc """
  Sends presence state to a connected client.

  If the socket carries a `presence_join_started_at` timer (stamped by `stamp_join_started_at/1`
  at join), this is the sync directly triggered by the socket's own join: it records the
  join-latency metric and clears the timer. A later resync - triggered by a track flipping
  presence on - finds no timer and records nothing, so it's never misattributed as join latency.
  """
  @spec sync(Socket.t()) :: {:ok, Socket.t()}
  def sync(%{assigns: %{presence_enabled?: false}} = socket), do: {:ok, socket}

  def sync(socket) when not is_private?(socket) do
    %{assigns: %{tenant_topic: topic}} = socket

    count_presence_event(socket)
    socket = push_presence_state(socket, topic)
    Logging.maybe_log_info(socket, :sync_presence)

    {:ok, socket}
  end

  def sync(socket) when not can_read_presence?(socket), do: {:ok, socket}

  def sync(socket) when can_read_presence?(socket) do
    %{tenant_topic: topic} = socket.assigns

    count_presence_event(socket)
    socket = push_presence_state(socket, topic)
    Logging.maybe_log_info(socket, :sync_presence)

    {:ok, socket}
  end

  defp push_presence_state(socket, topic) do
    Presence.watch(socket.assigns.tenant)
    state = Presence.list(socket.assigns.tenant, topic)
    push(socket, "presence_state", state)
    maybe_record_join_latency(socket, state)
  end

  defp maybe_record_join_latency(%{assigns: %{presence_join_started_at: started_at}} = socket, state)
       when not is_nil(started_at) do
    tracker_state = if map_size(state) == 0, do: :cold, else: :warm
    Metrics.record_join(started_at, socket.assigns.tenant, tracker_state)
    assign(socket, :presence_join_started_at, nil)
  end

  defp maybe_record_join_latency(socket, _state), do: socket

  @typep presence_error ::
           {:error, :invalid_presence_payload | :payload_size_exceeded | :presence_rate_limit_exceeded}
           | {:error, :presence_track_unauthorized, channel_name :: String.t()}
           | {:error, :unknown_presence_event, String.t()}
           | {:error, :unable_to_track_presence | :unable_to_set_policies | :rls_policy_error, term()}
           | {:error, :query_canceled, Postgrex.Error.t()}
           | {:error, :rpc_error, term()}
           | {:error,
              :missing_partition
              | :increase_connection_pool
              | :tenant_database_unavailable
              | :initializing
              | :tenant_database_connection_initializing
              | :tenant_db_too_many_connections
              | :connect_rate_limit_reached}

  @doc """
  Handles client events related to Presence.

  Presence events include:

  * track - used to store or update a client's state in the presence topic.
  * untrack - used to leave, and remove state from the presence topic.

  This function will apply rate limits and authorization to ensure that
  the client has access to the topic, and if so the event will be passed on
  to the presence system.

  On failure, returns `{:error, error, socket}` with the error for `ErrorCatalog.lookup/1`.
  Keep the returned socket so that a denied write policy is cached for the next track.

  When successful, returns `{:ok, socket, :resync | :no_resync}`.

  The third element of the tuple can be used to determine whether the client
  should get a full update of the current presence sync. At this point that is
  only set if a track call caused presence to flip from disabled to enabled for
  the channel.

  """
  @spec handle(map(), Socket.t()) ::
          {:ok, Socket.t(), :resync | :no_resync} | {:error, presence_error(), Socket.t()}
  def handle(%{"event" => event} = payload, socket) do
    event = String.downcase(event, :ascii)

    with :ok <- limit_client_presence_event(socket) do
      handle_presence_event(event, payload, socket)
    else
      error -> {:error, error, socket}
    end
  end

  def handle(_, socket), do: {:ok, socket, :no_resync}

  defp handle_presence_event("track", payload, socket) when not is_private?(socket) do
    track(socket, payload)
  end

  defp handle_presence_event("track", payload, socket)
       when is_private?(socket) and is_nil(socket.assigns.policies.presence.write) do
    %{assigns: %{authorization_context: authorization_context, policies: policies, tenant: tenant_id}} = socket

    # presence is being enabled by this track. Authorize presence.read now if it wasn't evaluated at
    # join (the join skips it when presence was disabled, leaving read nil) so the channel can gate
    # presence_diff for this socket, then authorize presence.write.
    with {:ok, policies} <- authorize(tenant_id, policies, authorization_context) do
      socket = assign(socket, :policies, policies)
      handle_presence_event("track", payload, socket)
    else
      error -> {:error, error, socket}
    end
  end

  defp handle_presence_event("track", payload, socket) when can_write_presence?(socket) do
    track(socket, payload)
  end

  defp handle_presence_event("track", _, socket) when not can_write_presence?(socket) do
    %{assigns: %{channel_name: channel_name}} = socket
    {:error, {:error, :presence_track_unauthorized, channel_name}, socket}
  end

  defp handle_presence_event("untrack", _, socket) do
    %{assigns: %{presence_key: presence_key, tenant_topic: tenant_topic, tenant: tenant}} = socket
    :ok = Presence.untrack(self(), tenant, tenant_topic, presence_key)
    {:ok, assign(socket, :presence_track_payload, nil), :no_resync}
  end

  defp handle_presence_event(event, _, socket), do: {:error, {:error, :unknown_presence_event, event}, socket}

  # Check whether a client is authorized to read and write to a private presence topic.
  #
  # This will be called when a client hasn't previously been authorized to ensure it has access.
  # We get the DB connection here, at the smallest scope, so we only need to get the connection
  # if we haven't previously done the authorization. handle_presence_event/3 checks this before
  # calling authorize/3.
  defp authorize(tenant_id, policies, authorization_context) do
    with {:ok, db_conn} <- Connect.lookup_or_start_connection(tenant_id) do
      authorize_presence(policies, db_conn, authorization_context)
    end
  end

  # Authorization returns an error it does not expect as it is, for example `{:error, :timeout}` from a remote
  # call. Presence reports those as unable_to_set_policies.
  defp authorize_presence(policies, db_conn, authorization_context) do
    with {:ok, policies} <- maybe_authorize_presence_read(policies, db_conn, authorization_context),
         {:ok, policies} <-
           Authorization.get_write_authorizations(policies, db_conn, authorization_context, :presence) do
      {:ok, policies}
    else
      {:error, reason, _error} = error when reason in [:rls_policy_error, :query_canceled] ->
        error

      {:error, reason} = error
      when reason in [:missing_partition, :increase_connection_pool, :tenant_database_unavailable] ->
        error

      {:error, reason} ->
        {:error, :unable_to_set_policies, reason}
    end
  end

  defp track(socket, payload) do
    %{assigns: %{presence_key: presence_key, tenant_topic: tenant_topic}} = socket

    payload = Map.get(payload, "payload", %{})

    with :ok <- check_track_payload(socket.assigns, payload),
         tenant <- Tenants.Cache.get_tenant_by_external_id(socket.assigns.tenant),
         :ok <- validate_payload_size(tenant, payload),
         tenant_metadata = Realtime.Telemetry.tenant_metadata(socket.assigns),
         _ <- RealtimeWeb.TenantBroadcaster.collect_payload_size(tenant_metadata, payload, :presence),
         _ <- count_presence_event(socket),
         {:ok, action, _} <- Presence.track(self(), socket.assigns.tenant, tenant_topic, presence_key, payload) do
      case action do
        :track ->
          resync =
            if socket.assigns.presence_enabled? do
              :no_resync
            else
              :resync
            end

          socket =
            socket
            |> assign(:presence_enabled?, true)
            |> assign(:presence_track_payload, payload)

          {:ok, socket, resync}

        :update ->
          {:ok, assign(socket, :presence_track_payload, payload), :no_resync}
      end
    else
      {:error, :no_payload_change} ->
        # no-op if payload hasn't changed
        {:ok, socket, :no_resync}

      {:error, _action, error} ->
        {:error, {:error, :unable_to_track_presence, error}, socket}

      {:error, reason} = error when reason in [:invalid_presence_payload, :payload_size_exceeded] ->
        {:error, error, socket}

      {:error, error} ->
        {:error, {:error, :unable_to_track_presence, error}, socket}
    end
  end

  # presence.read is left unevaluated (nil) at join when presence is disabled. Authorize it now that
  # presence is being enabled; otherwise it was already evaluated at join, so reuse it.
  defp maybe_authorize_presence_read(%{presence: %{read: nil}} = policies, db_conn, authorization_context) do
    Authorization.get_read_authorizations(policies, db_conn, authorization_context, presence_enabled?: true)
  end

  defp maybe_authorize_presence_read(policies, _db_conn, _authorization_context), do: {:ok, policies}

  defp check_track_payload(_assigns, payload) when not is_map(payload), do: {:error, :invalid_presence_payload}
  defp check_track_payload(%{presence_track_payload: payload}, payload), do: {:error, :no_payload_change}
  defp check_track_payload(_assigns, _payload), do: :ok

  defp count_presence_event(%{assigns: %{presence_rate_counter: presence_counter}}) do
    {:ok, _} = RateCounter.get(presence_counter)
    GenCounter.add(presence_counter.id)
  end

  # The bucket is an atomic, so taking a token needs no change to the socket
  defp limit_client_presence_event(%{assigns: %{presence_client_bucket: bucket}}) do
    case TokenBucket.take(bucket) do
      :ok -> :ok
      :error -> {:error, :presence_rate_limit_exceeded}
    end
  end

  defp validate_payload_size(tenant, payload), do: Tenants.validate_payload_size(tenant, payload)

  defp positive_integer_or(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer_or(_value, default), do: default
end
