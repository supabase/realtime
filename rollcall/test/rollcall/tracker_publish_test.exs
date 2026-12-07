defmodule Rollcall.TrackerPublishTest do
  use Rollcall.Case, async: true

  import Rollcall.NetworkHelpers
  import Rollcall.Tracker.Messages, only: [diff: 5, snapshot: 3, stamp: 2, wire_entry: 4]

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

  # Starts a tracker on the node `@node_a` of a new network, and subscribes the test process to the
  # partitions "p1" and "p2" on that node. A peer is silent for 2 ticks before the tracker purges it.
  defp start_subscribed_node(%{scope: scope}) do
    network = start_network()
    tracker = start_node(scope, network, @node_a, silence_threshold: 2)
    :ok = subscribe(network, scope, @node_a, "p1")
    :ok = subscribe(network, scope, @node_a, "p2")

    {:ok, network: network, tracker: tracker}
  end

  # Each test has its own scope, so one process has the label.
  defp publisher(scope) do
    assert [publisher] = Enum.filter(Process.list(), &(:proc_lib.get_label(&1) == {:rollcall_publisher, scope}))
    publisher
  end
end
