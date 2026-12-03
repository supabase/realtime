defmodule RealtimeWeb.TenantBroadcaster do
  @moduledoc """
  gen_rpc broadcaster

  Every broadcast emits the payload size of the tenant, so the functions take `tenant_metadata`,
  the value of `Realtime.Telemetry.tenant_metadata/1`: the tenant id together with the region of
  its database.
  """

  alias Phoenix.PubSub
  alias Realtime.Telemetry
  alias RealtimeWeb.RealtimeChannel.MessageDispatcher

  @type message_type :: :broadcast | :presence | :postgres_changes

  @spec pubsub_direct_broadcast(
          node :: node(),
          Telemetry.tenant_metadata(),
          PubSub.topic(),
          PubSub.message(),
          PubSub.dispatcher(),
          message_type
        ) ::
          :ok
  def pubsub_direct_broadcast(node, tenant_metadata, topic, message, dispatcher, message_type) do
    collect_payload_size(tenant_metadata, message, message_type)

    do_direct_broadcast(node, topic, message, dispatcher)

    :ok
  end

  # Remote
  defp do_direct_broadcast(node, topic, message, dispatcher) when node != node() do
    PubSub.direct_broadcast(node, Realtime.PubSub, topic, message, dispatcher)
  end

  # Local
  defp do_direct_broadcast(_node, topic, message, dispatcher) do
    PubSub.local_broadcast(Realtime.PubSub, topic, message, dispatcher)
  end

  @spec pubsub_broadcast(
          Telemetry.tenant_metadata(),
          PubSub.topic(),
          PubSub.message(),
          PubSub.dispatcher(),
          message_type
        ) ::
          :ok
  def pubsub_broadcast(%{tenant: tenant_id} = tenant_metadata, topic, message, dispatcher, message_type) do
    collect_payload_size(tenant_metadata, message, message_type)
    PubSub.broadcast(Realtime.PubSub, topic, tag_tenant(tenant_id, message, dispatcher, message_type), dispatcher)
    :ok
  end

  @spec pubsub_broadcast_from(
          Telemetry.tenant_metadata(),
          from :: pid,
          PubSub.topic(),
          PubSub.message(),
          PubSub.dispatcher(),
          message_type
        ) ::
          :ok
  def pubsub_broadcast_from(%{tenant: tenant_id} = tenant_metadata, from, topic, message, dispatcher, message_type) do
    collect_payload_size(tenant_metadata, message, message_type)

    PubSub.broadcast_from(
      Realtime.PubSub,
      from,
      topic,
      tag_tenant(tenant_id, message, dispatcher, message_type),
      dispatcher
    )

    :ok
  end

  # Tag broadcast messages with their tenant_id so the receiving node can attribute the fan-out
  # (see the telemetry in Realtime.GenRpcPubSub.Worker). Only tag when MessageDispatcher is the
  # dispatcher, since it is the component that unwraps the tag before delivery
  # Presence/postgres_changes stay untagged.
  defp tag_tenant(tenant_id, message, MessageDispatcher, :broadcast),
    do: {:tb, tenant_id, Realtime.Broadcast.Metrics.stamp(message)}

  defp tag_tenant(_tenant_id, message, _dispatcher, _message_type), do: message

  @payload_size_event [:realtime, :tenants, :payload, :size]

  @spec collect_payload_size(Telemetry.tenant_metadata(), payload :: term, message_type :: message_type) :: :ok
  def collect_payload_size(tenant_metadata, payload, message_type) when is_struct(payload) do
    # Extracting from struct so the __struct__ bit is not calculated as part of the payload
    collect_payload_size(tenant_metadata, Map.from_struct(payload), message_type)
  end

  def collect_payload_size(%{tenant: _, tenant_region: _} = tenant_metadata, payload, message_type) do
    :telemetry.execute(
      @payload_size_event,
      %{size: :erlang.external_size(payload)},
      Map.put(tenant_metadata, :message_type, message_type)
    )
  end
end
