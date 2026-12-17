defmodule Realtime.Tenants.BatchBroadcast do
  @moduledoc """
  Virtual schema with a representation of a batched broadcast.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias Realtime.Api.Tenant
  alias Realtime.GenCounter
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect

  alias RealtimeWeb.TenantBroadcaster

  # The errors of the tenant database connection that the authorization returns as they are
  @connection_errors [
    :missing_partition,
    :increase_connection_pool,
    :tenant_database_unavailable,
    :initializing,
    :tenant_database_connection_initializing,
    :tenant_db_too_many_connections,
    :connect_rate_limit_reached
  ]

  embedded_schema do
    embeds_many :messages, Message do
      field :event, :string
      field :topic, :string
      field :payload, :map
      field :private, :boolean, default: false
    end
  end

  @type message_result :: :ok | {:error, term()} | {:error, atom(), term()}

  @doc """
  Broadcasts a batch of messages.

  Returns `{:ok, results}` when the API accepts the batch, or `{:error, error, results}` when it rejects it.
  `results` has one result for each message, because the API accepts the batch even when it drops the
  messages of a private topic. The messages of a topic whose authorization gives no answer are dropped
  without a result. Each error is as `RealtimeWeb.ErrorCatalog.lookup/1` takes it. Nothing is logged.
  """
  @spec broadcast(
          auth_params :: map() | nil,
          tenant :: Tenant.t(),
          messages :: %{
            messages: list(%{id: String.t(), topic: String.t(), payload: map(), event: String.t(), private: boolean()})
          },
          super_user :: boolean()
        ) :: {:ok, [message_result()]} | {:error, term(), [message_result()]}
  def broadcast(auth_params, tenant, messages, super_user \\ false)

  def broadcast(%Plug.Conn{} = conn, %Tenant{} = tenant, messages, super_user) do
    auth_params = %{
      tenant_id: tenant.external_id,
      headers: conn.req_headers,
      claims: conn.assigns.claims,
      role: conn.assigns.role,
      sub: conn.assigns.sub
    }

    broadcast(auth_params, %Tenant{} = tenant, messages, super_user)
  end

  def broadcast(_auth_params, %Tenant{suspend: true}, messages, _super_user) do
    reject_all({:error, :tenant_suspended}, messages)
  end

  def broadcast(auth_params, %Tenant{} = tenant, messages, super_user) do
    with %Ecto.Changeset{valid?: true} = changeset <- changeset(%__MODULE__{}, messages, tenant),
         %Ecto.Changeset{changes: %{messages: messages}} = changeset,
         :ok <- check_private_only(tenant, messages),
         events_per_second_rate = Tenants.events_per_second_rate(tenant),
         :ok <- check_rate_limit(events_per_second_rate, tenant, length(messages)) do
      events =
        messages
        |> Enum.map(fn %{changes: event} -> event end)
        |> Enum.group_by(fn event -> Map.get(event, :private, false) end)

      # Handle events for public channel
      public_results =
        events
        |> Map.get(false, [])
        |> Enum.map(fn message ->
          send_message_and_count(tenant, events_per_second_rate, message, true)
          :ok
        end)

      # Handle events for private channel. Each topic is authorized once, and all of its messages
      # get the result of that check.
      private_results =
        events
        |> Map.get(true, [])
        |> Enum.group_by(fn event -> Map.get(event, :topic) end)
        |> Enum.flat_map(fn {topic, events} ->
          result = authorize_topic(tenant, auth_params, topic, super_user)

          if result == :ok do
            Enum.each(events, fn message -> send_message_and_count(tenant, events_per_second_rate, message, false) end)
          end

          result_per_message(result, events)
        end)

      {:ok, public_results ++ private_results}
    else
      %Ecto.Changeset{valid?: false} = changeset ->
        {:error, {:error, changeset}, changeset_results(changeset, messages)}

      {:error, :private_only, messages} ->
        reject_all({:error, :private_only}, messages)

      {:error, _} = error ->
        reject_all(error, messages)
    end
  end

  def broadcast(_, nil, _, _), do: {:error, {:error, :tenant_not_found}, []}

  defp changeset(payload, attrs, tenant) do
    payload
    |> cast(attrs, [])
    |> cast_embed(:messages, required: true, with: fn message, attrs -> message_changeset(message, tenant, attrs) end)
  end

  defp message_changeset(message, tenant, attrs) do
    message
    |> cast(attrs, [:id, :topic, :payload, :event, :private])
    |> maybe_put_private_change()
    |> validate_required([:topic, :payload, :event])
    |> validate_payload_size(tenant)
  end

  defp maybe_put_private_change(changeset) do
    case get_change(changeset, :private) do
      nil -> put_change(changeset, :private, false)
      _ -> changeset
    end
  end

  defp validate_payload_size(changeset, tenant) do
    payload = get_change(changeset, :payload)

    case Tenants.validate_payload_size(tenant, payload) do
      :ok -> changeset
      _ -> add_error(changeset, :payload, "Payload size exceeds tenant limit", validation: :payload_size)
    end
  end

  @event_type "broadcast"
  defp send_message_and_count(tenant, events_per_second_rate, message, public?) do
    tenant_topic = Tenants.tenant_topic(tenant, message.topic, public?)

    payload = %{"payload" => message.payload, "event" => message.event, "type" => "broadcast"}

    payload =
      if message[:id],
        do: Map.put(payload, "meta", %{"id" => message.id}),
        else: payload

    broadcast = %Phoenix.Socket.Broadcast{topic: message.topic, event: @event_type, payload: payload}

    GenCounter.add(events_per_second_rate.id)

    TenantBroadcaster.pubsub_broadcast(
      Realtime.Telemetry.tenant_metadata(tenant),
      tenant_topic,
      broadcast,
      :broadcast
    )
  end

  defp permissions_for_message(_, nil, _), do: nil

  defp permissions_for_message(tenant, auth_params, topic) do
    with {:ok, db_conn} <- Connect.lookup_or_start_connection(tenant.external_id) do
      auth_params =
        auth_params
        |> Map.put(:topic, topic)
        |> Map.put(:tenant_region, Realtime.Telemetry.tenant_region(tenant))
        |> Authorization.build_authorization_params()

      case Authorization.get_write_authorizations(db_conn, auth_params, :broadcast) do
        {:ok, policies} -> policies
        {:error, :not_found} -> nil
        error -> error
      end
    end
  end

  defp check_private_only(%Tenant{private_only: true}, messages) do
    if Enum.any?(messages, &public_message?/1), do: {:error, :private_only, messages}, else: :ok
  end

  defp check_private_only(_tenant, _messages), do: :ok

  defp public_message?(%Ecto.Changeset{} = message), do: get_field(message, :private) == false

  defp check_rate_limit(events_per_second_rate, %Tenant{} = tenant, total_messages_to_broadcast) do
    %{max_events_per_second: max_events_per_second} = tenant
    {:ok, %{avg: events_per_second}} = RateCounter.get(events_per_second_rate)

    cond do
      events_per_second > max_events_per_second -> {:error, :rate_limit_exceeded}
      total_messages_to_broadcast + events_per_second > max_events_per_second -> {:error, :batch_too_large}
      true -> :ok
    end
  end

  # Every message gets the error of the batch. `params` is what the client sent, so the count comes from it.
  defp reject_all(error, params), do: {:error, error, List.duplicate(error, message_count(params))}

  defp message_count(%{"messages" => messages}), do: message_count(messages)
  defp message_count(%{messages: messages}), do: message_count(messages)
  defp message_count(messages) when is_list(messages), do: length(messages)
  # No list of messages, so the whole request counts once
  defp message_count(_params), do: 1

  # Super users are not authorized per topic. A nil result means there is no answer to count, so the
  # messages of that topic are dropped without a result.
  defp authorize_topic(_tenant, _auth_params, _topic, true), do: :ok

  defp authorize_topic(tenant, auth_params, topic, false) do
    case permissions_for_message(tenant, auth_params, topic) do
      %Policies{broadcast: %BroadcastPolicies{write: true}} ->
        :ok

      %Policies{broadcast: %BroadcastPolicies{}} ->
        {:error, :unauthorized, "You do not have permissions to write to this Channel topic"}

      {:error, reason, _} = error when reason in [:rls_policy_error, :query_canceled, :rpc_error] ->
        error

      {:error, reason} = error when reason in @connection_errors ->
        error

      {:error, error} ->
        {:error, :unable_to_set_policies, error}

      {:error, _, _} = error ->
        {:error, :unable_to_set_policies, error}

      _ ->
        nil
    end
  end

  defp result_per_message(nil, _events), do: []
  defp result_per_message(result, events), do: List.duplicate(result, length(events))

  # An invalid message rejects the whole batch, but each message gets its own error. A valid message gets
  # :batch_rejected. When an entry is not an object, `cast_embed` keeps no message changesets, so every entry
  # gets the error of the batch and the count comes from `params`, what the client sent.
  defp changeset_results(changeset, params) do
    case get_change(changeset, :messages) do
      [_ | _] = message_changesets -> Enum.map(message_changesets, &message_result/1)
      _ -> List.duplicate({:error, changeset}, message_count(params))
    end
  end

  defp message_result(%Ecto.Changeset{valid?: true}), do: {:error, :batch_rejected}
  defp message_result(%Ecto.Changeset{} = message), do: {:error, message}
end
