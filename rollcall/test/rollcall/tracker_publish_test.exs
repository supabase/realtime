defmodule Rollcall.TrackerPublishTest do
  use Rollcall.Case, async: true

  import Rollcall.MockTransportHelpers, only: [mock_transport: 1, probe_publishes: 1, script_publish: 1]
  import Rollcall.NetworkHelpers
  import Rollcall.Tracker.Messages, only: [diff: 5, snapshot: 3, stamp: 2, wire_entry: 4]
  import Rollcall.TrackerHelpers, only: [remote_pid: 2]

  @node_a :a@host
  @probe :probe@host

  describe "a local change" do
    setup :start_subscribed_node

    test "a track publishes a diff with the join", %{tracker: tracker} do
      ref = track(tracker, start_client(), "p1", "key", %{n: 1})

      assert {[{^ref, "key", %{n: 1}}], []} = receive_diff("p1")
    end

    test "a track of the same key publishes one diff with the leave and the join", %{tracker: tracker} do
      client = start_client()
      old = track(tracker, client, "p1", "key", %{n: 1})
      receive_diff("p1")

      new = track(tracker, client, "p1", "key", %{n: 2})

      assert {[{^new, "key", %{n: 2, rc_prev_ref: ^old}}], [{^old, "key", %{n: 1}}]} = receive_diff("p1")
    end

    test "an untrack publishes a diff with the leave, its key and its meta", %{tracker: tracker} do
      client = start_client()
      ref = track(tracker, client, "p1", "key", %{n: 1})
      receive_diff("p1")

      untrack(tracker, client, "p1", "key")

      assert {[], [{^ref, "key", %{n: 1}}]} = receive_diff("p1")
    end

    test "the exit of a tracked process publishes a diff with the leave", %{tracker: tracker} do
      client = spawn(fn -> Process.sleep(:infinity) end)
      ref = track(tracker, client, "p1", "key", %{n: 1})
      receive_diff("p1")

      Process.exit(client, :kill)

      assert {[], [{^ref, "key", %{n: 1}}]} = receive_diff("p1")
    end
  end

  describe "a change from a peer" do
    setup :start_subscribed_node

    setup %{scope: scope, network: network} do
      {:ok, probe: join_probe(network, scope, @probe)}
    end

    test "a snapshot publishes one diff for each partition", %{probe: probe} do
      send_from_probe(
        probe,
        snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{n: 1}), wire_entry("p2", "b", "k2", %{})])
      )

      assert {[{"a", "k1", %{n: 1}}], []} = receive_diff("p1")
      assert {[{"b", "k2", %{}}], []} = receive_diff("p2")
    end

    test "a diff publishes its joins and its leaves", %{probe: probe} do
      send_from_probe(probe, snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{m: 1})]))
      receive_diff("p1")

      send_from_probe(probe, diff(self(), stamp(1, 2), 1, [wire_entry("p1", "b", "k2", %{n: 1})], ["a"]))

      assert {[{"b", "k2", %{n: 1}}], [{"a", "k1", %{m: 1}}]} = receive_diff("p1")
    end

    test "a snapshot that drops an entry publishes it as a leave with its meta", %{probe: probe} do
      send_from_probe(
        probe,
        snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{n: 1}), wire_entry("p2", "b", "k2", %{n: 2})])
      )

      receive_diff("p1")
      receive_diff("p2")

      send_from_probe(probe, snapshot(self(), stamp(1, 2), [wire_entry("p1", "a", "k1", %{n: 1})]))

      assert {[], [{"b", "k2", %{n: 2}}]} = receive_diff("p2")
    end

    test "the purge of a silent peer publishes its entries as leaves", %{probe: probe, tracker: tracker} do
      send_from_probe(
        probe,
        snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{n: 1}), wire_entry("p1", "b", "k2", %{n: 2})])
      )

      receive_diff("p1")

      tick(tracker, 2)

      assert {[], leaves} = receive_diff("p1")
      assert Enum.sort(leaves) == [{"a", "k1", %{n: 1}}, {"b", "k2", %{n: 2}}]
    end
  end

  describe "a change that does nothing" do
    setup :start_subscribed_node

    test "publishes no diff", %{tracker: tracker, scope: scope, network: network} do
      probe = join_probe(network, scope, @probe)
      send_from_probe(probe, snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{})]))
      receive_diff("p1")

      untrack(tracker, start_client(), "p1", "missing")
      send_from_probe(probe, snapshot(self(), stamp(1, 2), [wire_entry("p1", "a", "k1", %{})]))
      tick(tracker, 1)

      refute_receive {:rollcall_diff, _, _, _}, 100
    end

    # The tracker commits no change for a change from a peer that does nothing either. Each source
    # goes through the same check, so one source covers them.
    test "sends nothing to the publisher", %{tracker: tracker, scope: scope} do
      publisher = publisher(scope)
      # The test process gets a trace message for each message that reaches the publisher.
      :erlang.trace(publisher, true, [:receive])

      untrack(tracker, start_client(), "p1", "missing")

      refute_receive {:trace, ^publisher, :receive, _message}, 100
    end
  end

  # Each test starts a tracker with the mock transport, and no network.
  describe "a tracker with a transport of the test" do
    setup :mock_transport

    test "the view holds the change when the publisher publishes the diff", %{scope: scope, rollcall: rollcall} do
      probe_publishes(rollcall)
      tracker = start_tracker_with(scope, rollcall, {Rollcall.MockTransport, []})

      {:ok, ref} = Rollcall.track(rollcall, self(), scope, "p1", "key", %{})
      assert_receive {:published, "p1", {[{^ref, "key", %{}}], []}, [{^ref, "key", %{}}]}

      :ok = Rollcall.untrack(rollcall, self(), scope, "p1", "key")
      assert_receive {:published, "p1", {[], [{^ref, "key", %{}}]}, []}

      origin = remote_pid(@node_a, 1)
      send(tracker, {:deliver, scope, snapshot(origin, stamp(1, 1), [wire_entry("p1", "a", "k", %{})])})
      assert_receive {:published, "p1", {[{"a", "k", %{}}], []}, [{"a", "k", %{}}]}
    end

    # The changes come from each source: calls, a message from a peer and the exit of a client.
    # Each publish waits 20 ms, so the two tracks keep the publisher busy for 40 ms. A diff that does
    # not go through the publisher gets to the transport after 20 ms, before the second track.
    test "the transport gets the diffs in the order of the changes", %{scope: scope, rollcall: rollcall} do
      script_publish(to: self(), delay_ms: 20)
      tracker = start_tracker_with(scope, rollcall, {Rollcall.MockTransport, []})
      peer = remote_pid(@probe, 1)
      client = start_client()

      ref_1 = track(tracker, client, "p1", "key_1")
      ref_2 = track(tracker, start_client(), "p1", "key_2")
      send(tracker, {:deliver, scope, snapshot(peer, stamp(1, 1), [wire_entry("p1", "peer_ref", "peer_key", %{})])})
      Process.exit(client, :kill)

      assert receive_published("p1") == {[{ref_1, "key_1", %{}}], []}
      assert receive_published("p1") == {[{ref_2, "key_2", %{}}], []}
      assert receive_published("p1") == {[{"peer_ref", "peer_key", %{}}], []}
      assert receive_published("p1") == {[], [{ref_1, "key_1", %{}}]}
    end

    # The window is a tenth of the heartbeat period. The first track publishes at once, and the
    # publisher holds the tracks after it for the rest of the window.
    test "a heartbeat period of 1000 ms holds the changes for 100 ms", %{scope: scope, rollcall: rollcall} do
      script_publish(to: self())

      tracker =
        start_tracker_with(scope, rollcall, {Rollcall.MockTransport, []}, heartbeat_period_in_ms: 1_000)

      ref_1 = track(tracker, start_client(), "p1", "key_1")
      assert_receive {:published, "p1", {[{^ref_1, "key_1", %{}}], []}}
      first_at = System.monotonic_time(:millisecond)

      ref_2 = track(tracker, start_client(), "p1", "key_2")
      ref_3 = track(tracker, start_client(), "p1", "key_3")
      {joins, []} = receive_published("p1")
      held_ms = System.monotonic_time(:millisecond) - first_at

      assert Enum.sort(joins) == Enum.sort([{ref_2, "key_2", %{}}, {ref_3, "key_3", %{}}])
      assert held_ms >= 95
      assert held_ms < 500
    end

    @tag :capture_log
    test "a publish that does not return :ok stops the publisher, and the link stops the tracker", %{
      scope: scope,
      rollcall: rollcall
    } do
      script_publish(result: :error)
      tracker = start_tracker_with(scope, rollcall, {Rollcall.MockTransport, []})
      publisher = publisher(scope)
      publisher_monitor = Process.monitor(publisher)
      tracker_monitor = Process.monitor(tracker)
      client = start_client()

      # The tracker stops during the call, so the call runs in its own process.
      spawn(fn -> track(tracker, client, "p1", "key") end)

      assert_receive {:DOWN, ^publisher_monitor, :process, ^publisher, {{:badmatch, :error}, _stack}}, 1_000
      assert_receive {:DOWN, ^tracker_monitor, :process, ^tracker, {{:badmatch, :error}, _stack}}, 1_000
    end
  end

  # Starts a tracker on the node `@node_a` of a new network, and subscribes the test process to the
  # partitions "p1" and "p2" on that node. A peer is silent for 2 ticks before the tracker purges it.
  defp start_subscribed_node(%{scope: scope}) do
    network = start_network()
    tracker = start_node(scope, network, @node_a, silence_threshold: 2)
    :ok = subscribe(network, scope, @node_a, "p1")
    :ok = subscribe(network, scope, @node_a, "p2")

    {:ok, network: network, tracker: tracker}
  end

  defp start_tracker_with(scope, rollcall, transport, opts \\ []) do
    opts = Keyword.merge([name: rollcall, heartbeat_period_in_ms: :manual, transport: transport], opts)
    start_supervised!({Rollcall.Tracker, {scope, opts}})
  end

  # Each test has its own scope, so one process has the label.
  defp publisher(scope) do
    assert [publisher] = Enum.filter(Process.list(), &(:proc_lib.get_label(&1) == {:rollcall_publisher, scope}))
    publisher
  end

  defp receive_published(partition) do
    receive do
      {:published, ^partition, diff} -> diff
    after
      1_000 -> flunk("No diff for the partition #{inspect(partition)} within 1000 ms")
    end
  end
end
