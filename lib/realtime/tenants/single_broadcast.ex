defmodule Realtime.Tenants.SingleBroadcast do
  @moduledoc """
  Handles single broadcast messages via the /api/broadcast/:topic/events/:event API.

  Unlike the batch API, this API:
  - Takes topic and event from URL path
  - Sends single message (no batching)

  This module supports both JSON and binary payloads via Content-Type header:
  - application/json
  - application/octet-stream
  """
  use Ecto.Schema
  use Realtime.Logs
  import Ecto.Changeset

  alias Realtime.Api.JsonPayload
  alias Realtime.Api.Tenant
  alias Realtime.FeatureFlags
  alias Realtime.GenCounter
  alias Realtime.Messages
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect

  alias RealtimeWeb.RequestMetrics
  alias RealtimeWeb.Socket.UserBroadcast
  alias RealtimeWeb.TenantBroadcaster

  @primary_key false
  embedded_schema do
    field :topic, :string
    field :event, :string
    # any JSON value for JSON, binary for binary
    field :payload, :any, virtual: true
    field :private, :boolean, default: false
    # "json" or "binary"
    field :content_type, :string
  end

  @type content_type :: :json | :binary
  @type result :: :ok | {:error, term()} | {:error, atom(), String.t()}

  @doc """
  Broadcasts a single message to the specified topic.

  ## Parameters
  - `auth_params` - `%Realtime.Tenants.Authorization{}` struct
  - `tenant` - Tenant struct
  - `topic` - Channel topic from URL (e.g., "room:123")
  - `event` - Event name from URL (e.g., "message")
  - `payload` - Message payload (any decoded JSON value for JSON, binary for binary)
  - `content_type` - :json or :binary
  - `opts`
    - `:private` - Whether this is a private broadcast (requires authorization). Defaults to `false`
    - `:persist` - What the sender asked for, parsed by `Realtime.Messages.parse_persist/1`.
                   Requires `:private` and defaults to `nil` (disabled).
  """
  @spec broadcast(
          Authorization.t(),
          Tenant.t(),
          String.t(),
          String.t(),
          JsonPayload.t() | binary(),
          content_type(),
          keyword()
        ) :: {result(), RequestMetrics.outcome()}
  def broadcast(auth_params, tenant, topic, event, payload, content_type, opts \\ [])

  def broadcast(_auth_params, %Tenant{suspend: true}, _topic, _event, _payload, _content_type, _opts) do
    with_outcome({:error, :forbidden, "Tenant is suspended"}, :tenant_suspended)
  end

  def broadcast(auth_params, %Tenant{} = tenant, topic, event, payload, content_type, opts) do
    private = Keyword.get(opts, :private, false)
    persist = Keyword.get(opts, :persist)

    with %Ecto.Changeset{valid?: true} <-
           validate_message(topic, event, private, payload, content_type, persist, tenant),
         :ok <- check_private_only(tenant, private),
         events_per_second_rate = Tenants.events_per_second_rate(tenant),
         :ok <- check_rate_limit(events_per_second_rate, tenant) do
      if private do
        handle_private_message(
          tenant,
          auth_params,
          topic,
          event,
          payload,
          content_type,
          events_per_second_rate,
          persist
        )
      else
        send_message_and_count(tenant, events_per_second_rate, topic, event, payload, content_type, _public? = true)
        {:ok, :success}
      end
    else
      %Ecto.Changeset{valid?: false} = changeset ->
        with_outcome({:error, changeset}, changeset_error_code(changeset))

      {:error, :forbidden, _} = error ->
        with_outcome(error, :private_only)

      {:error, :too_many_requests, _} = error ->
        with_outcome(error, :rate_limit_exceeded)
    end
  end

  defp check_private_only(%Tenant{private_only: true}, false),
    do: {:error, :forbidden, "This project only allows private channels"}

  defp check_private_only(_tenant, _private), do: :ok

  defp validate_message(topic, event, private, payload, content_type, persist, tenant) do
    %__MODULE__{}
    |> cast(%{topic: topic, event: event, private: private, content_type: to_string(content_type)}, [
      :topic,
      :event,
      :private,
      :content_type
    ])
    |> put_change(:payload, payload)
    |> validate_required([:topic, :event, :content_type])
    |> validate_payload_present(content_type, payload)
    |> validate_inclusion(:content_type, ["json", "binary"])
    |> validate_payload_size(tenant, content_type)
    |> validate_persist_is_private(persist)
  end

  # `:persist` is not a field on this schema, only the name the caller used. The error is reported
  # under that name so the response points at the parameter they sent.
  defp validate_persist_is_private(changeset, persist) do
    if not is_nil(persist) and get_field(changeset, :private) == false do
      add_error(changeset, :persist, "can only be used on private channels")
    else
      changeset
    end
  end

  defp validate_payload_present(changeset, content_type, payload) do
    case {content_type, payload} do
      # Binary payloads: <<>> is valid, nil is not
      {:binary, payload} when is_binary(payload) ->
        changeset

      {:binary, nil} ->
        add_error(changeset, :payload, "can't be blank")

      # JSON payloads: any JSON value, including null, the same as realtime.send()
      {:json, _} ->
        changeset

      _ ->
        changeset
    end
  end

  defp validate_payload_size(changeset, tenant, content_type) do
    payload = get_change(changeset, :payload)

    if is_nil(payload) do
      changeset
    else
      case content_type do
        :json ->
          case Tenants.validate_payload_size(tenant, payload) do
            :ok -> changeset
            _ -> add_error(changeset, :payload, "Payload size exceeds tenant limit", validation: :payload_size)
          end

        :binary when is_binary(payload) ->
          # For binary, we check the actual byte size plus overhead
          # to match the behavior of validate_payload_size which uses erlang.external_size
          # Binary external size is byte_size + some overhead for the term encoding
          max_payload_size = tenant.max_payload_size_in_kb * 1000 + 500
          payload_size = :erlang.external_size(payload)

          if payload_size > max_payload_size do
            add_error(changeset, :payload, "Payload size exceeds tenant limit", validation: :payload_size)
          else
            changeset
          end

        :binary ->
          # Not a binary, will fail validation
          changeset
      end
    end
  end

  defp handle_private_message(tenant, auth_params, topic, event, payload, content_type, rate_counter, persist) do
    persist = if FeatureFlags.enabled?("broadcast_persistence", tenant.external_id), do: persist

    with {:ok, db_conn} <- Connect.lookup_or_start_connection(tenant.external_id),
         {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}} = policies} <-
           permissions_for_message(db_conn, auth_params, topic, persist) do
      # A message that is persisted goes out with the id it is stored with, see BroadcastHandler
      message_id = if policies.broadcast.persist == true and is_map(persist), do: Ecto.UUID.generate()
      send_message_and_count(tenant, rate_counter, topic, event, payload, content_type, false, message_id)

      maybe_persist(
        message_id: message_id,
        policies: policies,
        db_conn: db_conn,
        tenant_id: tenant.external_id,
        topic: topic,
        event: event,
        payload: {content_type, payload},
        persist: persist
      )

      {:ok, :success}
    else
      {:ok, %Policies{}} ->
        with_outcome({:error, :forbidden, "Unauthorized"}, :unauthorized)

      {:error, :rls_policy_error, error} ->
        log_error("RlsPolicyError", error)
        with_outcome({:error, :unprocessable_entity, "RLS policy error"}, :rls_policy_error)

      {:error, :query_canceled, error} ->
        log_error("QueryCanceled", error)
        with_outcome({:error, :unprocessable_entity, "Query canceled"}, :query_canceled)

      {:error, :rpc_error, error} ->
        log_error("RpcError", error)
        with_outcome({:error, :internal_server_error, "RPC error"}, :unable_to_handle_broadcast)

      {:error, :missing_partition} ->
        log_error("MissingPartition", "Realtime was unable to find the expected messages partition")
        with_outcome({:error, :unprocessable_entity, "Missing messages partition"}, :missing_partition)

      {:error, :increase_connection_pool} ->
        with_outcome({:error, :too_many_requests, "Connection pool exhausted"}, :increase_connection_pool)

      {:error, :tenant_database_unavailable} ->
        log_error("UnableToConnectToProject", "Realtime was unable to connect to the project database")
        with_outcome({:error, :unprocessable_entity, "Tenant database unavailable"}, :unable_to_connect_to_project)

      {:error, :initializing} ->
        with_outcome({:error, :unprocessable_entity, "Tenant database initializing"}, :initializing_project_connection)

      {:error, :tenant_database_connection_initializing} ->
        with_outcome(
          {:error, :unprocessable_entity, "Tenant database connection initializing"},
          :initializing_project_connection
        )

      {:error, :tenant_db_too_many_connections} ->
        log_error("DatabaseLackOfConnections", "Database can't accept more connections, Realtime won't connect")

        with_outcome(
          {:error, :unprocessable_entity, "Tenant database has too many connections"},
          :database_lack_of_connections
        )

      {:error, :connect_rate_limit_reached} ->
        with_outcome(
          {:error, :unprocessable_entity, "Connect rate limit reached"},
          :database_connection_rate_limit_reached
        )

      {:error, error} ->
        log_error("UnableToSetPolicies", error)
        with_outcome({:error, :internal_server_error, "Unable to authorize broadcast"}, :unable_to_set_policies)
    end
  end

  # Saves the message when the policy allows it and the sender asked for it.
  #
  # This API has no ACK, so it only enqueues the message. Messages that are not persisted are logged by
  # `Realtime.Messages`.
  #
  # ## Options
  #
  #   * `:policies` - the policy answer for this request
  #   * `:db_conn` - the tenant database connection
  #   * `:tenant_id` - the tenant the message belongs to
  #   * `:topic` - the channel topic, used as the row's topic
  #   * `:event` - the event name
  #   * `:payload` - the message payload tagged with its content type
  #   * `:persist` - what the sender asked for, or `nil` to not save the message
  #   * `:message_id` - the id the message was broadcast with
  #
  # All are required.
  @spec maybe_persist(keyword()) :: :ok
  defp maybe_persist(opts) do
    persist = Keyword.fetch!(opts, :persist)

    with %Policies{broadcast: %BroadcastPolicies{persist: true}} <- Keyword.fetch!(opts, :policies),
         true <- is_map(persist) do
      Messages.persist(
        Keyword.fetch!(opts, :db_conn),
        Keyword.fetch!(opts, :tenant_id),
        Keyword.fetch!(opts, :topic),
        Keyword.fetch!(opts, :event),
        Keyword.fetch!(opts, :payload),
        id: Keyword.fetch!(opts, :message_id),
        expires_at: Messages.expires_at(persist.ttl)
      )
    end

    :ok
  end

  defp permissions_for_message(db_conn, auth_params, topic, persist) do
    auth_params = %{auth_params | topic: topic}
    extensions = if is_nil(persist), do: [:broadcast], else: [:broadcast, :persistence]

    Authorization.get_write_authorizations(db_conn, auth_params, extensions)
  end

  defp check_rate_limit(events_per_second_rate, %Tenant{} = tenant) do
    %{max_events_per_second: max_events_per_second} = tenant
    {:ok, %{avg: events_per_second}} = RateCounter.get(events_per_second_rate)

    if events_per_second >= max_events_per_second do
      {:error, :too_many_requests, "You have exceeded your rate limit"}
    else
      :ok
    end
  end

  defp send_message_and_count(
         tenant,
         events_per_second_rate,
         topic,
         event,
         payload,
         content_type,
         public?,
         message_id \\ nil
       ) do
    tenant_topic = Tenants.tenant_topic(tenant, topic, public?)

    broadcast =
      case content_type do
        :json ->
          build_json_broadcast(tenant_topic, event, payload, message_id)

        :binary ->
          build_binary_broadcast(tenant_topic, event, payload, message_id)
      end

    GenCounter.add(events_per_second_rate.id)

    TenantBroadcaster.pubsub_broadcast(
      Realtime.Telemetry.tenant_metadata(tenant),
      tenant_topic,
      broadcast,
      :broadcast
    )
  end

  defp build_json_broadcast(topic, event, payload, message_id) do
    %UserBroadcast{
      topic: topic,
      user_event: event,
      # We don't use Jason.encode_to_iodata because this message will be sent through gen_rpc which will
      # call term_to_iovec and then binary_to_term from the remote peer. All of this is more expensive on an
      # iolist compared to a single binary. Reconstructing a single binary is cheaper than an iolist
      user_payload: Jason.encode!(payload),
      user_payload_encoding: :json,
      metadata: message_metadata(message_id)
    }
  end

  defp build_binary_broadcast(topic, event, binary, message_id) do
    %UserBroadcast{
      topic: topic,
      user_event: event,
      user_payload: binary,
      user_payload_encoding: :binary,
      metadata: message_metadata(message_id)
    }
  end

  defp message_metadata(nil), do: nil
  defp message_metadata(message_id), do: %{"id" => message_id}

  defp with_outcome(result, error_code), do: {result, RequestMetrics.classify_broadcast_error(error_code)}

  # A payload size error names the cause, even when the changeset has other errors.
  defp changeset_error_code(changeset) do
    if Enum.any?(changeset.errors, &payload_size_error?/1), do: :payload_size_exceeded, else: :invalid_request
  end

  defp payload_size_error?({field, {_message, opts}}), do: field == :payload and opts[:validation] == :payload_size
end
