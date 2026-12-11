defmodule RealtimeWeb.RealtimeChannel.FastlaneSenderTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phoenix.Socket.Broadcast
  alias Phoenix.Socket.V1
  alias RealtimeWeb.RealtimeChannel.FastlaneSender
  alias RealtimeWeb.Socket.UserBroadcast
  alias RealtimeWeb.Socket.V2Serializer

  defmodule TestSerializer do
    def fastlane!(msg) do
      Agent.update(TestSerializer, fn count -> count + 1 end)
      {:encoded, msg}
    end
  end

  describe "sender/8" do
    test "info level" do
      assert FastlaneSender.sender(self(), Serializer, "realtime:topic", :info, "tenant_id") ==
               {FastlaneSender,
                {:rc_fastlane, self(), Serializer, "realtime:topic", :info, "tenant_id", MapSet.new(), true, true}}
    end

    test "presence_read? defaults to true and can be set to false" do
      assert FastlaneSender.sender(
               self(),
               Serializer,
               "realtime:topic",
               :info,
               "tenant_id",
               MapSet.new(),
               false
             ) ==
               {FastlaneSender,
                {:rc_fastlane, self(), Serializer, "realtime:topic", :info, "tenant_id", MapSet.new(), false, true}}
    end

    test "non-info level" do
      assert FastlaneSender.sender(self(), Serializer, "realtime:topic", :warning, "tenant_id") ==
               {FastlaneSender,
                {:rc_fastlane, self(), Serializer, "realtime:topic", :warning, "tenant_id", MapSet.new(), true, true}}
    end

    test "replayed message ids" do
      assert FastlaneSender.sender(
               self(),
               Serializer,
               "realtime:topic",
               :warning,
               "tenant_id",
               MapSet.new([1])
             ) ==
               {FastlaneSender,
                {:rc_fastlane, self(), Serializer, "realtime:topic", :warning, "tenant_id", MapSet.new([1]), true, true}}
    end

    test "broadcast_read? defaults to true and can be set to false" do
      assert FastlaneSender.sender(
               self(),
               Serializer,
               "realtime:topic",
               :info,
               "tenant_id",
               MapSet.new(),
               true,
               false
             ) ==
               {FastlaneSender,
                {:rc_fastlane, self(), Serializer, "realtime:topic", :info, "tenant_id", MapSet.new(), true, false}}
    end
  end

  describe "send/4 and finalize/1" do
    setup do
      {:ok, _pid} =
        start_supervised(%{
          id: TestSerializer,
          start: {Agent, :start_link, [fn -> 0 end, [name: TestSerializer]]}
        })

      :ok
    end

    test "dispatches messages to fastlane subscribers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant123", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"

      assert_receive {:encoded, %Broadcast{event: "event", payload: %{data: "test"}, topic: "realtime:topic"}}
      assert_receive {:encoded, %Broadcast{event: "event", payload: %{data: "test"}, topic: "realtime:topic"}}

      assert Agent.get(TestSerializer, & &1) == 1

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "skips a subscriber whose serializer cannot encode the message instead of crashing" do
      parent = self()

      other = spawn(fn -> receive do: (msg -> send(parent, {:other, msg})) end)

      # 300 bytes is over V2Serializer's 255-byte user_event limit, so encoding it raises.
      oversized = %UserBroadcast{
        topic: "some:other:topic",
        user_event: String.duplicate("e", 300),
        user_payload: "payload",
        user_payload_encoding: :binary
      }

      subscribers = [
        {spawn(fn -> :ok end),
         {:rc_fastlane, self(), V2Serializer, "realtime:binary", :warning, "tenant123", MapSet.new(), true, true}},
        {spawn(fn -> :ok end),
         {:rc_fastlane, other, TestSerializer, "realtime:text", :warning, "tenant123", MapSet.new(), true, true}}
      ]

      assert dispatch(subscribers, self(), oversized) == :ok

      assert_receive {:other, {:encoded, %UserBroadcast{topic: "realtime:text"}}}
    end

    test "does not dispatch broadcast messages to subscribers denied broadcast.read" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, false}}
      ]

      for msg <- [
            %Broadcast{topic: "some:other:topic", event: "broadcast", payload: %{data: "test"}},
            %UserBroadcast{topic: "some:other:topic", user_event: "event", user_payload: %{data: "test"}}
          ] do
        assert dispatch(subscribers, from_pid, msg) == :ok
      end

      assert Agent.get(TestSerializer, & &1) == 0
      refute_receive _any

      # system/operations events are not gated on broadcast.read
      system = %Broadcast{topic: "some:other:topic", event: "system", payload: %{status: "ok"}}
      assert dispatch(subscribers, from_pid, system) == :ok

      assert_receive {:encoded, %Broadcast{event: "system", topic: "realtime:topic"}}
    end

    test "strips the {:tb, tenant_id, msg} tenant tag before dispatching to fastlane subscribers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      # TenantBroadcaster tags broadcasts with their tenant_id; dispatch/3 must unwrap so the
      # downstream fastlane path (and the client) only ever sees the underlying struct.
      assert dispatch(subscribers, from_pid, {:tb, "tenant123", msg}) == :ok

      assert_receive {:encoded, %Broadcast{event: "event", payload: %{data: "test"}, topic: "realtime:topic"}}
      assert Agent.get(TestSerializer, & &1) == 1

      # The {:tb, ...} wrapper never reaches subscribers
      refute_receive {:tb, _, _}
      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "delivers the {:tb, tenant_id, msg} tag unchanged to subscribers without the sender" do
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {self(), :not_fastlane},
        {self(), :not_fastlane}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      assert dispatch(subscribers, from_pid, {:tb, "tenant123", msg}) == :ok

      # Only the sender strips the tag. Phoenix.PubSub delivers it as is to other subscriptions.
      assert_receive {:tb, "tenant123", ^msg}
      assert_receive {:tb, "tenant123", ^msg}

      assert Agent.get(TestSerializer, & &1) == 0
    end

    test "delivers messages it does not handle unchanged to the channel process" do
      fastlane = FastlaneSender.sender(self(), TestSerializer, "realtime:topic", :error, "tenant123")

      assert dispatch([{self(), fastlane}], :none, :some_message) == :ok

      assert_receive :some_message
      assert Agent.get(TestSerializer, & &1) == 0
    end

    test "dispatches 'presence_diff' messages to fastlane subscribers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant456", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant456", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "presence_diff", payload: %{data: "test"}}

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"

      assert_receive {:encoded, %Broadcast{event: "presence_diff", payload: %{data: "test"}, topic: "realtime:topic"}}
      assert_receive {:encoded, %Broadcast{event: "presence_diff", payload: %{data: "test"}, topic: "realtime:topic"}}

      assert Agent.get(TestSerializer, & &1) == 1

      assert Realtime.GenCounter.get(Realtime.Tenants.presence_events_per_second_key("tenant456")) == 2

      refute_receive _any
    end

    test "does not dispatch 'presence_diff' messages to subscribers denied presence.read" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        # allowed: presence_read? == true -> fastlaned
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant789", MapSet.new(), true, true}},
        # denied: presence_read? == false -> withheld
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant789", MapSet.new(), false, true}},
        # unknown: presence_read? == nil -> routed to the channel process (raw, unencoded)
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant789", MapSet.new(), nil, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "presence_diff", payload: %{data: "test"}}

      assert dispatch(subscribers, from_pid, msg) == :ok

      # Only the allowed subscriber is encoded/delivered to its fastlane pid.
      assert_receive {:encoded, %Broadcast{event: "presence_diff", payload: %{data: "test"}, topic: "realtime:topic"}}
      assert Agent.get(TestSerializer, & &1) == 1

      # The nil subscriber is routed to its channel process wrapped, for handle_info to gate.
      assert_receive {:subscriber,
                      {:authorize_presence_diff,
                       %Broadcast{event: "presence_diff", payload: %{data: "test"}, topic: "some:other:topic"}}}

      # The presence counter only counts the fastlaned (allowed) subscriber.
      assert Realtime.GenCounter.get(Realtime.Tenants.presence_events_per_second_key("tenant789")) == 1

      refute_receive _any
    end

    test "records one latency observation per fastlane subscriber of a sampled presence_diff" do
      tenant = "tenant-sampled-#{System.unique_integer([:positive])}"
      attach_presence_telemetry(tenant)
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')
      local_node = Realtime.Nodes.short_node_id_from_name(node())

      subscribers = [
        # the tracking client itself: skipped by the sender
        {from_pid, {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}},
        # denied presence.read: withheld, so not notified and not measured
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), false, true}},
        # two subscribers that receive the frame
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}},
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}}
      ]

      stamped_at = System.system_time(:millisecond) - 7

      msg = %Broadcast{
        topic: "realtime:topic",
        event: "presence_diff",
        payload: %{
          joins: %{
            "alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1", :_rt => %{ts: stamped_at, node: local_node}}]}
          },
          leaves: %{}
        }
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      # Delivered frames carry no envelope.
      assert_receive {:encoded, %Broadcast{event: "presence_diff", payload: %{joins: joins}}}
      assert_receive {:encoded, %Broadcast{event: "presence_diff", payload: %{joins: ^joins}}}
      assert %{"alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1"}]}} == joins

      # One observation per notified subscriber, measured on this node, over the fastlane.
      for _ <- 1..2 do
        assert_receive {:telemetry, [:realtime, :presence, :notify, :latency], %{latency: latency},
                        %{tenant: ^tenant, action: :track, origin: :local, path: :fastlane, implementation: :phoenix}}

        assert latency >= 7
      end

      refute_receive {:telemetry, _, _, _}
      refute_receive {:encoded, _}
    end

    test "routes a sampled presence_diff to channel processes as received, unstripped and unrecorded" do
      tenant = "tenant-channel-#{System.unique_integer([:positive])}"
      attach_presence_telemetry(tenant)
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      # presence.read not evaluated yet: the channel process decides, so it strips and records itself.
      subscribers = [
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), nil, true}}
      ]

      msg = %Broadcast{
        topic: "realtime:topic",
        event: "presence_diff",
        payload: %{
          joins: %{
            "alice" => %{
              metas: [
                %{"name" => "alice", :phx_ref => "a1", :_rt => %{ts: System.system_time(:millisecond), node: "n1"}}
              ]
            }
          },
          leaves: %{}
        }
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      assert_receive {:authorize_presence_diff, ^msg}

      refute_receive {:telemetry, _, _, _}
      refute_receive {:encoded, _}
    end

    test "records every envelope of a multi-join diff for every fastlane subscriber" do
      tenant = "tenant-multi-#{System.unique_integer([:positive])}"
      attach_presence_telemetry(tenant)
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')
      now = System.system_time(:millisecond)
      local_node = Realtime.Nodes.short_node_id_from_name(node())

      subscribers = [
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}},
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}}
      ]

      # Two tracks collapsed into one diff, as a remote heartbeat delta would carry them.
      msg = %Broadcast{
        topic: "realtime:topic",
        event: "presence_diff",
        payload: %{
          joins: %{
            "alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1", :_rt => %{ts: now - 10, node: local_node}}]},
            "bob" => %{
              metas: [
                %{"name" => "bob", :phx_ref => "b2", :phx_ref_prev => "b1", :_rt => %{ts: now - 900, node: "other"}}
              ]
            }
          },
          leaves: %{}
        }
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      events =
        for _ <- 1..4 do
          assert_receive {:telemetry, [:realtime, :presence, :notify, :latency], _, %{tenant: ^tenant} = metadata}
          {metadata.action, metadata.origin}
        end

      assert Enum.sort(events) == [{:track, :local}, {:track, :local}, {:update, :remote}, {:update, :remote}]

      refute_receive {:telemetry, _, _, _}
      assert_receive {:encoded, _}
      assert_receive {:encoded, _}
    end

    test "an unsampled presence_diff records nothing" do
      tenant = "tenant-unsampled-#{System.unique_integer([:positive])}"
      attach_presence_telemetry(tenant)
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {self(), {:rc_fastlane, self(), TestSerializer, "realtime:topic", :error, tenant, MapSet.new(), true, true}}
      ]

      msg = %Broadcast{
        topic: "realtime:topic",
        event: "presence_diff",
        payload: %{joins: %{"alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1"}]}}, leaves: %{}}
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      assert_receive {:encoded, ^msg}
      refute_receive {:telemetry, _, _, _}
    end

    test "does not dispatch messages to fastlane subscribers if they already replayed it" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')
      replaeyd_message_ids = MapSet.new(["123"])

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", replaeyd_message_ids, true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant123", replaeyd_message_ids, true,
          true}}
      ]

      msg = %Broadcast{
        topic: "some:other:topic",
        event: "event",
        payload: %{"data" => "test", "meta" => %{"id" => "123"}}
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      assert Agent.get(TestSerializer, & &1) == 0

      refute_receive _any
    end

    test "does not dispatch UserBroadcast to fastlane subscribers if they already replayed it" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')
      replayed_message_ids = MapSet.new(["abc"])

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", replayed_message_ids, true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant123", replayed_message_ids, true,
          true}}
      ]

      msg = %UserBroadcast{
        topic: "some:other:topic",
        user_event: "event",
        user_payload: Jason.encode!(%{data: "test"}),
        user_payload_encoding: :json,
        metadata: %{"id" => "abc"}
      }

      assert dispatch(subscribers, from_pid, msg) == :ok

      assert Agent.get(TestSerializer, & &1) == 0

      refute_receive _any
    end

    test "payload is not a map" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, "tenant123", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: "not a map"}

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"

      assert_receive {:encoded, %Broadcast{event: "event", payload: "not a map", topic: "realtime:topic"}}
      assert_receive {:encoded, %Broadcast{event: "event", payload: "not a map", topic: "realtime:topic"}}

      assert Agent.get(TestSerializer, & &1) == 1

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "encodes message separately for each unique serializer and join topic combination" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      # Four subscribers: same serializer, two different join_topics (two each)
      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic-a", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic-a", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic-b", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic-b", :info, "tenant123", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic-a"
      assert log =~ "Received message on realtime:topic-b"

      # Serializer called once per unique {serializer, join_topic} pair (2 topics = 2 calls)
      assert Agent.get(TestSerializer, & &1) == 2

      # Each topic gets encoded with the correct topic rewritten
      assert_receive {:encoded, %Broadcast{event: "event", topic: "realtime:topic-a"}}
      assert_receive {:encoded, %Broadcast{event: "event", topic: "realtime:topic-a"}}
      assert_receive {:encoded, %Broadcast{event: "event", topic: "realtime:topic-b"}}
      assert_receive {:encoded, %Broadcast{event: "event", topic: "realtime:topic-b"}}

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "dispatches messages to non fastlane subscribers" do
      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {self(), :not_fastlane},
        {self(), :not_fastlane}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      assert dispatch(subscribers, from_pid, msg) == :ok

      assert_receive %Phoenix.Socket.Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}
      assert_receive %Phoenix.Socket.Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      # TestSerializer is not called
      assert Agent.get(TestSerializer, & &1) == 0
    end

    test "dispatches Broadcast to V1 & V2 Serializers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}}
      ]

      msg = %Broadcast{topic: "some:other:topic", event: "event", payload: %{data: "test"}}

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"

      # Receive 2 messages using V1
      assert_receive {:socket_push, :text, message_v1}
      assert_receive {:socket_push, :text, ^message_v1}

      assert Jason.decode!(message_v1) == %{
               "event" => "event",
               "payload" => %{"data" => "test"},
               "ref" => nil,
               "topic" => "realtime:topic"
             }

      # Receive 2 messages using V2
      assert_receive {:socket_push, :text, message_v2}
      assert_receive {:socket_push, :text, ^message_v2}

      # V2 is an array format
      assert Jason.decode!(message_v2) == [nil, nil, "realtime:topic", "event", %{"data" => "test"}]

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "dispatches json UserBroadcast to V1 & V2 Serializers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}}
      ]

      user_payload = Jason.encode!(%{data: "test"})

      msg = %UserBroadcast{
        topic: "some:other:topic",
        user_event: "event123",
        user_payload: user_payload,
        user_payload_encoding: :json,
        metadata: %{"id" => "123", "replayed" => true}
      }

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"

      # Receive 2 messages using V1
      assert_receive {:socket_push, :text, message_v1}
      assert_receive {:socket_push, :text, ^message_v1}

      assert Jason.decode!(message_v1) == %{
               "event" => "broadcast",
               "payload" => %{
                 "event" => "event123",
                 "meta" => %{"id" => "123", "replayed" => true},
                 "payload" => %{"data" => "test"},
                 "type" => "broadcast"
               },
               "ref" => nil,
               "topic" => "realtime:topic"
             }

      # Receive 2 messages using V2
      assert_receive {:socket_push, :binary, message_v2}
      assert_receive {:socket_push, :binary, ^message_v2}

      encoded_metadata = Jason.encode!(%{"id" => "123", "replayed" => true})
      metadata_size = byte_size(encoded_metadata)

      # binary payload structure
      assert message_v2 ==
               <<
                 # user broadcast = 4
                 4::size(8),
                 # topic_size
                 14,
                 # user_event_size
                 8,
                 # metadata_size
                 metadata_size,
                 # json encoding
                 1::size(8),
                 "realtime:topic",
                 "event123"
               >> <> encoded_metadata <> user_payload

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end

    test "dispatches binary UserBroadcast to V1 & V2 Serializers" do
      parent = self()

      subscriber_pid =
        spawn(fn ->
          loop = fn loop ->
            receive do
              msg ->
                send(parent, {:subscriber, msg})
                loop.(loop)
            end
          end

          loop.(loop)
        end)

      from_pid = :erlang.list_to_pid(~c'<0.2.1>')

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V1.JSONSerializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), V2Serializer, "realtime:topic", :info, "tenant123", MapSet.new(), true, true}}
      ]

      user_payload = <<123, 456, 789>>

      msg = %UserBroadcast{
        topic: "some:other:topic",
        user_event: "event123",
        user_payload: user_payload,
        user_payload_encoding: :binary,
        metadata: %{"id" => "123", "replayed" => true}
      }

      log =
        capture_log(fn ->
          assert dispatch(subscribers, from_pid, msg) == :ok
        end)

      assert log =~ "Received message on realtime:topic with payload: #{inspect(msg, pretty: true)}"
      assert log =~ "User payload encoding is not JSON"

      # Only prints once
      assert String.split(log, "User payload encoding is not JSON") |> length() == 2

      # No V1 message received as binary payloads are not supported
      refute_receive {:socket_push, :text, _message_v1}

      # Receive 2 messages using V2
      assert_receive {:socket_push, :binary, message_v2}
      assert_receive {:socket_push, :binary, ^message_v2}

      encoded_metadata = Jason.encode!(%{"id" => "123", "replayed" => true})
      metadata_size = byte_size(encoded_metadata)

      # binary payload structure
      assert message_v2 ==
               <<
                 # user broadcast = 4
                 4::size(8),
                 # topic_size
                 14,
                 # user_event_size
                 8,
                 # metadata_size
                 metadata_size,
                 # binary encoding
                 0::size(8),
                 "realtime:topic",
                 "event123"
               >> <> encoded_metadata <> user_payload

      assert_receive {:subscriber, :ensure_rate_counter}
      refute_receive _any
    end
  end

  describe "dispatch/3 events rate counter" do
    setup do
      {:ok, _pid} =
        start_supervised(%{
          id: TestSerializer,
          start: {Agent, :start_link, [fn -> 0 end, [name: TestSerializer]]}
        })

      tenant_id = Ecto.UUID.generate()
      tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant_id, "us-east-1")
      rate_args = Realtime.Tenants.events_per_second_rate(tenant_metadata, 100)
      # Wait for the immediate first tick so it does not reset the count mid-test
      RateCounterHelper.new!(rate_args)

      subscriber_pid = spawn_subscriber(self())

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, tenant_id, MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, tenant_id, MapSet.new(), true, true}},
        # denied broadcast.read: not delivered, not counted
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, tenant_id, MapSet.new(), true, false}}
      ]

      %{tenant_id: tenant_id, rate_args: rate_args, subscribers: subscribers}
    end

    test "counts delivered messages in bulk without messaging channels", %{
      rate_args: rate_args,
      subscribers: subscribers
    } do
      msg = %Broadcast{topic: "some:other:topic", event: "broadcast", payload: %{data: "test"}}

      assert dispatch(subscribers, self(), msg) == :ok

      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert Realtime.GenCounter.get(rate_args.id) == 2
      refute_receive {:subscriber, _}
    end

    test "counts using the tenant tag", %{tenant_id: tenant_id, rate_args: rate_args, subscribers: subscribers} do
      msg = %Broadcast{topic: "some:other:topic", event: "broadcast", payload: %{data: "test"}}

      assert dispatch([{self(), :not_fastlane} | subscribers], nil, {:tb, tenant_id, msg}) == :ok

      # The subscriber without the sender gets the tagged message
      assert_receive {:tb, ^tenant_id, %Broadcast{event: "broadcast"}}
      assert Realtime.GenCounter.get(rate_args.id) == 2
      refute_receive {:subscriber, _}
    end

    test "does not message channels when the limit is triggered", %{
      rate_args: rate_args,
      subscribers: subscribers
    } do
      {:ok, state} = Realtime.RateCounter.find(rate_args.id)
      Cachex.put!(Realtime.RateCounter, rate_args.id, %{state | limit: %{state.limit | triggered: true}})

      msg = %Broadcast{topic: "some:other:topic", event: "broadcast", payload: %{data: "test"}}

      assert dispatch(subscribers, self(), msg) == :ok

      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert Realtime.GenCounter.get(rate_args.id) == 2
      refute_receive {:subscriber, _}
    end
  end

  describe "dispatch/3 events rate counter not running" do
    setup do
      {:ok, _pid} =
        start_supervised(%{
          id: TestSerializer,
          start: {Agent, :start_link, [fn -> 0 end, [name: TestSerializer]]}
        })

      tenant_id = Ecto.UUID.generate()

      subscriber_pid = spawn_subscriber(self())

      subscribers = [
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, tenant_id, MapSet.new(), true, true}},
        {subscriber_pid,
         {:rc_fastlane, self(), TestSerializer, "realtime:topic", :warning, tenant_id, MapSet.new(), true, true}}
      ]

      %{tenant_id: tenant_id, subscribers: subscribers}
    end

    test "asks one delivered channel to start the counter", %{
      tenant_id: tenant_id,
      subscribers: subscribers
    } do
      key = Realtime.Tenants.events_per_second_key(tenant_id)
      assert Realtime.RateCounter.find(key) == {:error, :not_found}

      msg = %Broadcast{topic: "some:other:topic", event: "broadcast", payload: %{data: "test"}}

      assert dispatch(subscribers, self(), msg) == :ok

      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert_receive {:encoded, %Broadcast{event: "broadcast"}}
      assert_receive {:subscriber, :ensure_rate_counter}
      assert Realtime.GenCounter.get(key) == 2
      # The sender never starts the counter itself
      assert Realtime.RateCounter.find(key) == {:error, :not_found}
      refute_receive {:subscriber, _}
    end

    test "tagged presence_diff goes through the presence path and is not counted as an event", %{
      tenant_id: tenant_id,
      subscribers: subscribers
    } do
      msg = %Broadcast{topic: "some:other:topic", event: "presence_diff", payload: %{data: "test"}}

      assert dispatch(Enum.take(subscribers, 1), self(), {:tb, tenant_id, msg}) == :ok

      assert_receive {:encoded, %Broadcast{event: "presence_diff"}}
      assert Realtime.GenCounter.get(Realtime.Tenants.presence_events_per_second_key(tenant_id)) == 1
      assert Realtime.GenCounter.get(Realtime.Tenants.events_per_second_key(tenant_id)) == 0
      refute_receive {:subscriber, _}
    end
  end

  describe "dispatch/3 with a delivery stamp" do
    setup do
      tenant_id = "tenant-#{System.unique_integer([:positive])}"
      ref = :telemetry_test.attach_event_handlers(self(), [Realtime.Broadcast.Metrics.latency_event()])
      msg = %Broadcast{topic: "realtime:topic", event: "e", payload: %{}}
      %{tenant_id: tenant_id, ref: ref, msg: msg, message: {:tb, tenant_id, Realtime.Broadcast.Metrics.stamp(msg, 1.0)}}
    end

    test "sends the unstamped message to sockets and records one sample",
         %{tenant_id: tenant_id, ref: ref, message: message} do
      fastlane = FastlaneSender.sender(self(), V1.JSONSerializer, "realtime:a", :error, tenant_id)

      assert dispatch([{self(), fastlane}, {self(), :not_fastlane}], nil, message) == :ok

      assert_receive {:socket_push, :text, _}
      # A subscriber without the sender gets the message as published
      assert_receive ^message
      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id, origin: :local}}
      refute_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id}}
      refute_receive {:delivery_stamp, _, _, _}
    end

    test "records nothing when no fastlane socket was sent the message",
         %{tenant_id: tenant_id, ref: ref, message: message} do
      assert dispatch([{self(), :not_fastlane}], nil, message) == :ok

      refute_receive {_, ^ref, _, %{tenant: ^tenant_id}}
    end
  end

  defp spawn_subscriber(parent) do
    spawn(fn ->
      loop = fn loop ->
        receive do
          msg ->
            send(parent, {:subscriber, msg})
            loop.(loop)
        end
      end

      loop.(loop)
    end)
  end

  defp attach_presence_telemetry(tenant) do
    id = {__MODULE__, tenant}

    :telemetry.attach_many(
      id,
      [[:realtime, :presence, :notify, :latency], [:realtime, :presence, :notify, :discarded]],
      &__MODULE__.handle_presence_telemetry/4,
      %{pid: self(), tenant: tenant}
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Delivers like Phoenix.PubSub does for one Registry partition: subscriptions created with
  # FastlaneSender.sender/8 go through the sender, the others get the message as is. Entries take
  # either the sender/8 result or its bare metadata tuple.
  defp dispatch(subscribers, from, msg) do
    entries =
      Enum.map(subscribers, fn
        {pid, {FastlaneSender, metadata}} ->
          {pid, [FastlaneSender | metadata]}

        {pid, {:rc_fastlane, _, _, _, _, _, _, _, _} = metadata} ->
          {pid, [FastlaneSender | metadata]}

        entry ->
          entry
      end)

    Phoenix.PubSub.dispatch(entries, from, msg)
  end

  def handle_presence_telemetry(event, measurements, metadata, %{pid: pid, tenant: tenant}) do
    if metadata[:tenant] == tenant, do: send(pid, {:telemetry, event, measurements, metadata})
  end
end
