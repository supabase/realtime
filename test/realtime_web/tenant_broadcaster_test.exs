defmodule RealtimeWeb.TenantBroadcasterTest do
  # Usage of Clustered and changing Application env
  use Realtime.DataCase, async: false

  alias Phoenix.Socket.Broadcast

  alias RealtimeWeb.Endpoint
  alias RealtimeWeb.RealtimeChannel.FastlaneSender
  alias RealtimeWeb.TenantBroadcaster

  @topic "test-topic" <> to_string(__MODULE__)

  @aux_mod (quote do
              defmodule Subscriber do
                # Relay messages to testing node
                def subscribe(subscriber, topic) do
                  spawn(fn ->
                    RealtimeWeb.Endpoint.subscribe(topic)
                    send(subscriber, :ready)

                    receive do
                      msg ->
                        send(subscriber, {:relay, node(), msg})
                    end
                  end)
                end

                # Relay the fan-out telemetry emitted on this (receiving) node back to the test process.
                # Filter by tenant so an in-flight tagged broadcast from a prior test (different
                # tenant) can't leak into a later test's mailbox.
                def attach_fanout(dest, tenant) do
                  :telemetry.attach(
                    {__MODULE__, dest},
                    [:realtime, :broadcast, :fanout, :node_delivery],
                    &__MODULE__.relay_fanout/4,
                    %{dest: dest, tenant: tenant}
                  )
                end

                def detach_fanout(dest), do: :telemetry.detach({__MODULE__, dest})

                def relay_fanout(_event, measurements, %{tenant: tenant} = metadata, %{dest: dest, tenant: tenant}) do
                  send(dest, {:fanout, measurements, metadata})
                end

                def relay_fanout(_event, _measurements, _metadata, _config), do: :ok

                # Register a Muster member for the tenant on this node without counting it as a
                # connected user, so routed broadcasts reach this node yet it still reports hit=false.
                def muster_join(tenant_id) do
                  scope = Application.fetch_env!(:realtime, :muster_scope)
                  pid = spawn(fn -> Process.sleep(:infinity) end)
                  :ok = Forum.Muster.join(scope, tenant_id, pid)
                end
              end
            end)

  setup_all do
    {:ok, node} = Clustered.start(@aux_mod)

    %{node: node}
  end

  setup context do
    tenant_id = random_string()
    topic = "#{@topic}:#{tenant_id}"
    Endpoint.subscribe(topic)

    :erpc.call(context.node, Subscriber, :subscribe, [self(), topic])
    assert_receive :ready

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    :telemetry.attach(
      __MODULE__,
      [:realtime, :tenants, :payload, :size],
      &__MODULE__.handle_telemetry/4,
      %{pid: self(), tenant: tenant_id}
    )

    {:ok, tenant_id: tenant_id, topic: topic}
  end

  describe "pubsub_broadcast/4" do
    test "pubsub_broadcast", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}
      expected_size = payload_size(message)
      join_remote(node, tenant_id)
      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      assert_receive {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}

      # Remote node received the broadcast
      assert_receive {:relay, ^node, {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end

    test "pubsub_broadcast list payload", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: ["a", %{"b" => "c"}, 1, 23]}
      expected_size = payload_size(message)
      join_remote(node, tenant_id)
      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      assert_receive {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}

      # Remote node received the broadcast
      assert_receive {:relay, ^node, {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end

    test "pubsub_broadcast string payload", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: "some text payload"}
      expected_size = payload_size(message)
      join_remote(node, tenant_id)
      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      assert_receive {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}

      # Remote node received the broadcast
      assert_receive {:relay, ^node, {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end
  end

  describe "pubsub_broadcast_from/5" do
    test "pubsub_broadcast_from", %{node: node, tenant_id: tenant_id, topic: topic} do
      parent = self()

      spawn_link(fn ->
        Endpoint.subscribe(topic)
        send(parent, :ready)

        receive do
          msg -> send(parent, {:other_process, msg})
        end
      end)

      assert_receive :ready

      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}
      expected_size = payload_size(message)

      join_remote(node, tenant_id)
      TenantBroadcaster.pubsub_broadcast_from(metadata(tenant_id), self(), topic, message, :broadcast)

      assert_receive {:other_process, {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}}

      # Remote node received the broadcast
      assert_receive {:relay, ^node, {:tb, ^tenant_id, {:delivery_stamp, _, _, ^message}}}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }

      # This process does not receive the message
      refute_receive _any
    end
  end

  describe "pubsub_direct_broadcast/6" do
    test "pubsub_direct_broadcast", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}
      expected_size = payload_size(message)

      TenantBroadcaster.pubsub_direct_broadcast(node(), metadata(tenant_id), topic, message, :broadcast)
      TenantBroadcaster.pubsub_direct_broadcast(node, metadata(tenant_id), topic, message, :broadcast)

      assert_receive ^message

      # Remote node received the broadcast
      assert_receive {:relay, ^node, ^message}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end

    test "pubsub_direct_broadcast list payload", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: ["a", %{"b" => "c"}, 1, 23]}
      expected_size = payload_size(message)

      TenantBroadcaster.pubsub_direct_broadcast(node(), metadata(tenant_id), topic, message, :broadcast)
      TenantBroadcaster.pubsub_direct_broadcast(node, metadata(tenant_id), topic, message, :broadcast)

      assert_receive ^message

      # Remote node received the broadcast
      assert_receive {:relay, ^node, ^message}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end

    test "pubsub_direct_broadcast string payload", %{node: node, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: "some text payload"}
      expected_size = payload_size(message)

      TenantBroadcaster.pubsub_direct_broadcast(node(), metadata(tenant_id), topic, message, :broadcast)
      TenantBroadcaster.pubsub_direct_broadcast(node, metadata(tenant_id), topic, message, :broadcast)

      assert_receive ^message

      # Remote node received the broadcast
      assert_receive {:relay, ^node, ^message}

      assert_receive {
        :telemetry,
        [:realtime, :tenants, :payload, :size],
        %{size: ^expected_size},
        %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}
      }
    end
  end

  describe "collect_payload_size/3" do
    test "emit telemetry for struct", %{tenant_id: tenant_id} do
      TenantBroadcaster.collect_payload_size(
        metadata(tenant_id),
        %Phoenix.Socket.Broadcast{event: "broadcast", payload: %{"a" => "b"}},
        :broadcast
      )

      assert_receive {:telemetry, [:realtime, :tenants, :payload, :size], %{size: 65},
                      %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :broadcast}}
    end

    test "emit telemetry for map", %{tenant_id: tenant_id} do
      TenantBroadcaster.collect_payload_size(
        metadata(tenant_id),
        %{event: "broadcast", payload: %{"a" => "b"}},
        :postgres_changes
      )

      assert_receive {:telemetry, [:realtime, :tenants, :payload, :size], %{size: 53},
                      %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :postgres_changes}}
    end

    test "emit telemetry for non-map", %{tenant_id: tenant_id} do
      TenantBroadcaster.collect_payload_size(metadata(tenant_id), "some blob", :presence)

      assert_receive {:telemetry, [:realtime, :tenants, :payload, :size], %{size: 15},
                      %{tenant: ^tenant_id, tenant_region: "us-east-1", message_type: :presence}}
    end
  end

  describe "broadcast fan-out tagging" do
    setup %{node: node, tenant_id: tenant_id} do
      :ok = :erpc.call(node, Subscriber, :attach_fanout, [self(), tenant_id])
      on_exit(fn -> :erpc.call(node, Subscriber, :detach_fanout, [self()]) end)
      :ok
    end

    test "tags :broadcast messages so the receiving node measures fan-out",
         %{node: node, tenant_id: tenant_id, topic: topic} do
      # Tagged broadcasts are routed through Muster, so the remote node must hold the tenant
      :ok = :erpc.call(node, Subscriber, :muster_join, [tenant_id])
      scope = Application.fetch_env!(:realtime, :muster_scope)
      assert_eventually router_targets(scope, tenant_id) == {:ok, [node]}

      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      # The receiving node holds no connection for this tenant -> hit=false. Generous timeout: the
      # telemetry is emitted on the remote node and relayed back across the cluster hop.
      assert_receive {:fanout, %{local_tenant_users: 0}, %{tenant: ^tenant_id, hit: false}}, 5000
    end

    test "does not tag non-broadcast message types", %{tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :presence)

      refute_receive {:fanout, _, _}
    end
  end

  # The origin's local dispatch crosses no node boundary, so it is never counted as a fan-out
  # delivery. Only nodes that receive the broadcast from another node measure it.
  describe "fan-out telemetry on the sending node" do
    setup do
      ref = :telemetry_test.attach_event_handlers(self(), [[:realtime, :broadcast, :fanout, :node_delivery]])
      %{ref: ref}
    end

    test "pubsub_broadcast does not measure the sender's own local dispatch",
         %{ref: ref, tenant_id: tenant_id, topic: topic} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      refute_receive {[:realtime, :broadcast, :fanout, :node_delivery], ^ref, _, %{tenant: ^tenant_id}}
    end

    test "pubsub_broadcast does not measure even when the sender holds a connection for the tenant",
         %{ref: ref, tenant_id: tenant_id, topic: topic} do
      :ok = Realtime.UsersCounter.add(self(), tenant_id)
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      refute_receive {[:realtime, :broadcast, :fanout, :node_delivery], ^ref, _, %{tenant: ^tenant_id}}
    end

    test "pubsub_broadcast_from does not measure the sender's own local dispatch", %{
      ref: ref,
      tenant_id: tenant_id,
      topic: topic
    } do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast_from(metadata(tenant_id), self(), topic, message, :broadcast)

      refute_receive {[:realtime, :broadcast, :fanout, :node_delivery], ^ref, _, %{tenant: ^tenant_id}}
    end
  end

  describe "delivery timing" do
    setup %{tenant_id: tenant_id} do
      topic = "delivery:#{tenant_id}"
      meta = FastlaneSender.fastlane_metadata(self(), Phoenix.Socket.V1.JSONSerializer, topic, :error, tenant_id)
      :ok = Endpoint.subscribe(topic, sender: FastlaneSender.sender(meta))
      ref = :telemetry_test.attach_event_handlers(self(), [Realtime.Broadcast.Metrics.latency_event()])
      %{topic: topic, ref: ref}
    end

    test "a local fastlane delivery is timed", %{tenant_id: tenant_id, topic: topic, ref: ref} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :broadcast)

      assert_receive {:socket_push, :text, _}

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, %{latency: latency},
                      %{tenant: ^tenant_id, origin: :local}}
                     when is_integer(latency)
    end

    test "untagged messages are not timed", %{tenant_id: tenant_id, topic: topic, ref: ref} do
      message = %Broadcast{topic: topic, event: "an event", payload: %{"a" => "b"}}

      TenantBroadcaster.pubsub_broadcast(metadata(tenant_id), topic, message, :presence)

      assert_receive {:socket_push, :text, _}
      refute_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id}}
    end
  end

  defp metadata(tenant_id), do: Realtime.Telemetry.tenant_metadata(tenant_id, "us-east-1")

  # Tagged broadcasts are routed through Muster, so the remote node must hold the tenant
  defp join_remote(node, tenant_id) do
    :ok = :erpc.call(node, Subscriber, :muster_join, [tenant_id])
    scope = Application.fetch_env!(:realtime, :muster_scope)
    assert_eventually router_targets(scope, tenant_id) == {:ok, [node]}
  end

  # targets/3 is only authoritative on the tenant's router node
  defp router_targets(scope, tenant_id) do
    with {:ok, router} <- Forum.Muster.router(scope, tenant_id) do
      :erpc.call(router, Forum.Muster, :targets, [scope, tenant_id, Forum.Muster.view_hash(scope)])
    end
  end

  def handle_telemetry(event, measures, metadata, %{pid: pid, tenant: tenant}) do
    if metadata[:tenant] == tenant do
      send(pid, {:telemetry, event, measures, metadata})
    end
  end

  # Mirrors TenantBroadcaster.collect_payload_size/3: the wire size depends on the message
  # (including its per-test topic), so derive it rather than hardcoding. Exact-size regressions
  # for fixed inputs are covered by the "collect_payload_size/3" describe block.
  defp payload_size(%_{} = message), do: :erlang.external_size(Map.from_struct(message))
end
