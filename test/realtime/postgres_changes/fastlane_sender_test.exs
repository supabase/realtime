defmodule Realtime.PostgresChanges.FastlaneSenderTest do
  use ExUnit.Case, async: true
  use Mimic

  import PostgresChangesHelpers, only: [attach_telemetry: 2, attach_undelivered: 1]
  import WaitForIt

  alias Phoenix.Socket.Broadcast
  alias Phoenix.Socket.V1.JSONSerializer
  alias Realtime.PostgresChanges.FastlaneSender

  @fallback [:realtime, :postgres_changes, :fastlane, :fallback]

  defmodule FakeSerializer do
    def fastlane!(msg), do: {:encoded, msg}
  end

  defmodule FailingSerializer do
    def fastlane!(%{topic: "realtime:exit"}), do: exit(:boom)
    def fastlane!(%{topic: "realtime:slow"}), do: Process.sleep(:infinity)
    def fastlane!(msg), do: JSONSerializer.fastlane!(msg)
  end

  setup do
    %{tenant_id: "tenant-#{System.unique_integer([:positive])}"}
  end

  # Subscribes a channel-like process whose transport is the test process; returns its pid and binary ids.
  defp subscriber(tenant_id, topic, opts \\ []) do
    test = self()
    ids = for n <- 1..Keyword.get(opts, :ids, 1), do: {UUID.string_to_binary!(UUID.uuid1()), n}
    serializer = Keyword.get(opts, :serializer, JSONSerializer)
    metadata = {:subscriber_fastlane, test, serializer, ids, topic, Keyword.get(opts, :new_api?, true)}

    pid =
      spawn_link(fn ->
        :ok = FastlaneSender.subscribe(tenant_id, metadata)
        send(test, :subscribed)
        Process.sleep(:infinity)
      end)

    assert_receive :subscribed
    {pid, Enum.map(ids, &elem(&1, 0))}
  end

  defp decode({:socket_push, :text, iodata}), do: iodata |> IO.iodata_to_binary() |> Jason.decode!()

  defp received_pushes(count \\ 0) do
    receive do
      {:socket_push, :text, _} -> received_pushes(count + 1)
    after
      0 -> count
    end
  end

  describe "deliver/4" do
    test "delivers only to the subscriptions it is given", %{tenant_id: tenant_id} do
      {_, [a]} = subscriber(tenant_id, "realtime:a")
      {_, [_b]} = subscriber(tenant_id, "realtime:b")

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), [a])

      assert_receive {:socket_push, :text, _} = push
      assert %{"topic" => "realtime:a"} = decode(push)
      refute_receive {:socket_push, _, _}
    end

    test "sends each channel the bytes its serializer's fastlane!/1 encodes", %{tenant_id: tenant_id} do
      payload = Jason.encode!(%{"record" => %{"id" => 1, "text" => "é\"\\"}, "type" => "UPDATE"})

      for serializer <- [JSONSerializer, Phoenix.Socket.V2.JSONSerializer, RealtimeWeb.Socket.V2Serializer],
          new_api? <- [true, false],
          topic <- ["realtime:a", ~s(realtime:quote"back\\slash), "realtime:ünïcødé-😀"] do
        {pid, ids} = subscriber(tenant_id, topic, serializer: serializer, new_api?: new_api?, ids: 2)

        :ok = FastlaneSender.deliver(tenant_id, "UPDATE", payload, ids)

        broadcast =
          if new_api?,
            do: %Broadcast{
              topic: topic,
              event: "postgres_changes",
              payload: %{ids: [1, 2], data: Jason.Fragment.new(payload)}
            },
            else: %Broadcast{topic: topic, event: "UPDATE", payload: Jason.Fragment.new(payload)}

        {:socket_push, opcode, expected} = serializer.fastlane!(broadcast)
        assert_received {:socket_push, ^opcode, frame}
        assert IO.iodata_to_binary(frame) == IO.iodata_to_binary(expected)
        refute_received {:socket_push, _, _}
        Process.unlink(pid)
        Process.exit(pid, :kill)
      end
    end

    test "a serializer it doesn't know encodes each channel's broadcast", %{tenant_id: tenant_id} do
      {_, [a]} = subscriber(tenant_id, "realtime:a", serializer: FakeSerializer)
      {_, [b]} = subscriber(tenant_id, "realtime:b", serializer: FakeSerializer, new_api?: false)

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", "{}", [a, b])

      assert_received {:encoded, %Broadcast{topic: "realtime:a", event: "postgres_changes", payload: %{ids: [1]}}}
      assert_received {:encoded, %Broadcast{topic: "realtime:b", event: "INSERT"}}
    end

    test "a channel with several matching bindings gets one message, reporting only the ones that match",
         %{tenant_id: tenant_id} do
      {_, [a1, _a2, a3]} = subscriber(tenant_id, "realtime:a", ids: 3)

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), [a3, a1])

      assert_receive {:socket_push, :text, _} = push
      assert %{"topic" => "realtime:a", "payload" => %{"ids" => [1, 3]}} = decode(push)
      refute_receive {:socket_push, _, _}
    end

    test "many channels get one message each, and every channel gets a change before the next one",
         %{tenant_id: tenant_id} do
      channels = for n <- 1..2_500, do: elem(subscriber(tenant_id, "realtime:c#{n}", ids: 2), 1)
      ids = Enum.concat(channels)

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), ids)
      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":2}), ids)

      pushes =
        for _ <- 1..5_000 do
          assert_receive {:socket_push, :text, _} = push
          %{"topic" => topic, "payload" => %{"data" => %{"id" => id}}} = decode(push)
          {topic, id}
        end

      refute_receive {:socket_push, _, _}
      assert pushes |> Enum.take(2_500) |> Enum.map(&elem(&1, 1)) |> Enum.uniq() == [1]
      assert pushes |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.values() |> Enum.uniq() == [[1, 2]]
    end

    test "ids of another tenant are not looked up", %{tenant_id: tenant_id} do
      {_, [a]} = subscriber(tenant_id, "realtime:a")

      :ok = FastlaneSender.deliver("other-tenant", "INSERT", ~s({"id":1}), [a])

      refute_receive {:socket_push, _, _}
    end

    test "subscribing again replaces the channel's subscriptions, and they go away with the channel",
         %{tenant_id: tenant_id} do
      test = self()
      bin_id = UUID.string_to_binary!(UUID.uuid1())
      metadata = {:subscriber_fastlane, test, JSONSerializer, [{bin_id, 1}], "realtime:a", true}

      pid =
        spawn(fn ->
          :ok = FastlaneSender.subscribe(tenant_id, metadata)
          :ok = FastlaneSender.subscribe(tenant_id, metadata)
          send(test, :subscribed)
          Process.sleep(:infinity)
        end)

      assert_receive :subscribed
      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), [bin_id])
      assert_receive {:socket_push, :text, _}
      refute_receive {:socket_push, _, _}

      Process.exit(pid, :kill)
      topic = FastlaneSender.topic(tenant_id, bin_id)
      wait!(Registry.lookup(Realtime.PubSub, topic) == [], timeout: 500, interval: 10)
      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), [bin_id])
      refute_receive {:socket_push, _, _}
    end

    test "a JSON serializer encodes a change once for all its channels, each frame filled with its own topic and ids",
         %{tenant_id: tenant_id} do
      serializer = JSONSerializer
      test = self()
      fallback = attach_telemetry(@fallback, fn _ -> test in Process.get(:"$callers", []) end)
      ids = for i <- 1..50, do: hd(elem(subscriber(tenant_id, "realtime:t#{i}"), 1))

      Code.ensure_loaded!(serializer)
      1 = :erlang.trace_pattern({serializer, :fastlane!, 1}, true, [:local])
      on_exit(fn -> :erlang.trace_pattern({serializer, :fastlane!, 1}, false, [:local]) end)

      # A process doesn't get trace messages of its own calls, so another one delivers.
      sender =
        Task.async(fn ->
          receive do
            :send -> FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), ids)
          end
        end)

      :erlang.trace(sender.pid, true, [:call, {:tracer, self()}])
      send(sender.pid, :send)
      assert Task.await(sender) == :ok

      assert_receive {:trace, _, :call, {^serializer, :fastlane!, [_]}}
      refute_receive {:trace, _, :call, {^serializer, :fastlane!, [_]}}, 100
      refute_received {^fallback, _, _}

      topics =
        for _ <- 1..50 do
          assert_received {:socket_push, :text, _} = push
          assert %{"topic" => topic, "payload" => %{"ids" => [1], "data" => %{"id" => 1}}} = decode(push)
          topic
        end

      assert Enum.sort(topics) == Enum.sort(for i <- 1..50, do: "realtime:t#{i}")
    end

    test "a JSON serializer whose frame can't be split into a template encodes each channel's broadcast and says so",
         %{tenant_id: tenant_id} do
      serializer = RealtimeWeb.Socket.V2Serializer
      stub(serializer, :fastlane!, fn _broadcast -> {:socket_push, :text, "a frame without holes"} end)
      test = self()
      fallback = attach_telemetry(@fallback, fn _ -> self() == test end)
      ids = for i <- 1..3, do: hd(elem(subscriber(tenant_id, "realtime:t#{i}", serializer: serializer), 1))

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), ids)

      assert_received {^fallback, %{count: 1}, %{serializer: ^serializer}}
      refute_received {^fallback, _, _}
      for _ <- 1..3, do: assert_received({:socket_push, :text, "a frame without holes"})
      refute_received {:socket_push, _, _}
    end
  end

  describe "changes channels miss count as undelivered for the tenant" do
    test "a channel whose frame can't be encoded", %{tenant_id: tenant_id} do
      handler = attach_undelivered(tenant_id)
      {_, [bad]} = subscriber(tenant_id, <<0xFF>>)
      {_, [good]} = subscriber(tenant_id, "realtime:a")

      :ok = FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), [bad, good])

      assert_receive {:socket_push, :text, _} = push
      assert %{"topic" => "realtime:a"} = decode(push)
      assert_received {^handler, %{count: 1}, %{reason: :send_failed}}
      refute_received {^handler, _, _}
    end

    test "every channel of a fan-out task that exits", %{tenant_id: tenant_id} do
      handler = attach_undelivered(tenant_id)
      chunk = fan_out(tenant_id, "realtime:exit")

      assert_receive {^handler, %{count: ^chunk}, %{reason: :send_failed}}, 5_000
      refute_receive {^handler, _, _}, 100
      assert_receive {:delivered, :ok}, 20_000
      assert received_pushes() >= 1_000 - chunk
    end

    @tag timeout: 60_000
    test "every channel of a fan-out task that times out", %{tenant_id: tenant_id} do
      handler = attach_undelivered(tenant_id)
      chunk = fan_out(tenant_id, "realtime:slow")

      assert_receive {^handler, %{count: ^chunk}, %{reason: :fanout_timeout}}, 20_000
      refute_received {^handler, _, _}
      assert_receive {:delivered, :ok}, 20_000
      assert received_pushes() >= 1_000 - chunk
    end
  end

  describe "deliver_remote/5" do
    test "a tenant's changes go out from its remote sender and arrive at the node's subscribers in order",
         %{tenant_id: tenant_id} do
      {_, [a]} = subscriber(tenant_id, "realtime:a")
      remote = FastlaneSender.start_remote(%{tenant: tenant_id, tenant_region: "us-east-1"})

      for id <- 1..200, do: :ok = FastlaneSender.deliver_remote(remote, node(), "INSERT", ~s({"id":#{id}}), [a])

      ids =
        for _ <- 1..200 do
          assert_receive {:socket_push, :text, _} = push, 2_000
          get_in(decode(push), ["payload", "data", "id"])
        end

      assert ids == Enum.to_list(1..200)
      refute_receive {:socket_push, _, _}
    end
  end

  # Delivers one change to 1,000 channels, enough to fan out over tasks, one of which holds
  # `failing_topic`. Returns how many channels a task holds.
  defp fan_out(tenant_id, failing_topic) do
    ids =
      Enum.flat_map(1..999, fn n -> elem(subscriber(tenant_id, "realtime:c#{n}", serializer: FailingSerializer), 1) end) ++
        elem(subscriber(tenant_id, failing_topic, serializer: FailingSerializer), 1)

    test = self()
    spawn_link(fn -> send(test, {:delivered, FastlaneSender.deliver(tenant_id, "INSERT", ~s({"id":1}), ids)}) end)
    schedulers = System.schedulers_online()
    max(250, div(1_000 + schedulers - 1, schedulers))
  end
end
