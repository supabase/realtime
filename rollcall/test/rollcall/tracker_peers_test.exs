defmodule Rollcall.TrackerPeersTest do
  # The trace collector is global. Tests that use it cannot run concurrently.
  use Rollcall.Case, async: false
  use Rollcall.TraceHelpers

  import Rollcall.PeerHelpers
  import Rollcall.TrackerHelpers
  import Rollcall.Tracker.Messages, only: [diff: 5, request: 1, snapshot: 3, stamp: 2, wire_entry: 4]

  alias Rollcall.Tracker
  alias Rollcall.Tracker.Local
  alias Rollcall.Tracker.Peer

  # The tracker keeps one peer record for each node. It finds the record with
  # `node(origin)`. A snapshot or a diff from an unknown node creates the
  # record. A request does not. A tick counts a quiet period for each record,
  # and a record that reaches the threshold is deleted.
  #
  # The tests send `{:deliver, scope, message}` and `:tick` to the tracker, and
  # wait for the tracker to handle them. The tracker uses
  # `Rollcall.Transport.PassThrough`, which unwraps the delivery as it is. The
  # origins are pids on fake nodes.

  @node_a :a@host
  @node_b :b@host
  @threshold 3

  @message :rollcall_tracker_peer_message
  @purged :rollcall_tracker_peer_purged
  @dropped :rollcall_tracker_message_dropped

  describe "a message from an unknown node" do
    test "a snapshot creates the record for the node of the origin", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a", "b"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          assert refs(peers[@node_a]) == ["a", "b"]
          assert Peer.origin(peers[@node_a]) == origin

          [event] = expect_events(trace, @message, scope, 1)
          assert %{node: @node_a, leaves: [], behind: false} = event
          assert Enum.sort(event.joins) == ["a", "b"]
        end
      )
    end

    test "a diff creates a record that is behind", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, diff(origin, stamp(1, 4), 3, entries(["a"]), []))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          assert refs(peers[@node_a]) == []
          assert Peer.behind?(peers[@node_a])

          [event] = expect_events(trace, @message, scope, 1)
          assert %{node: @node_a, joins: [], leaves: [], behind: true} = event
        end
      )
    end

    test "a request creates no record", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, request(origin))
          tick(tracker, @threshold)
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert peers == %{}
          expect_events(trace, [@message, @purged], scope, 0)
        end
      )
    end
  end

  describe "a message from the local node" do
    test "creates no record and emits a dropped event for each message", %{scope: scope, rollcall: rollcall} do
      origin = self()

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          deliver(tracker, diff(origin, stamp(1, 4), 3, entries(["b"]), []))
          deliver(tracker, request(origin))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert peers == %{}
          expect_events(trace, @message, scope, 0)

          dropped = expect_events(trace, @dropped, scope, 3)
          assert Enum.all?(dropped, &(&1.reason == :local_origin and &1.message_scope == scope and &1.node == node()))
        end
      )
    end

    test "does not change a record of another node", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          deliver(tracker, snapshot(self(), stamp(9, 9), entries(["z"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          assert refs(peers[@node_a]) == ["a"]
          expect_events(trace, @message, scope, 1)
        end
      )
    end
  end

  describe "a message for another scope" do
    test "creates no record and emits a dropped event", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, "other-scope", snapshot(origin, stamp(1, 3), entries(["a"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert peers == %{}
          expect_events(trace, @message, scope, 0)

          assert [event] = expect_events(trace, @dropped, scope, 1)
          assert %{message_scope: "other-scope", node: @node_a, reason: :wrong_scope} = event
        end
      )
    end

    test "does not change a record of the scope", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          deliver(tracker, "other-scope", snapshot(origin, stamp(1, 4), entries(["z"])))
          deliver(tracker, "other-scope", request(origin))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert refs(peers[@node_a]) == ["a"]
          assert mark_tuple(peers[@node_a]) == {1, 3}
          expect_events(trace, @message, scope, 1)
          expect_events(trace, @dropped, scope, 2)
        end
      )
    end

    test "does not reset the silent count of the record", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold - 1)
          deliver(tracker, "other-scope", request(origin))
          tick(tracker, 1)
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert peers == %{}
          expect_events(trace, @purged, scope, 1)
        end
      )
    end
  end

  # A malformed message has no origin, so the event has no node.
  describe "a malformed message" do
    test "emits a dropped event and changes no state", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          state = Tracker.get_state(rollcall, scope)

          deliver(tracker, :not_a_message)
          deliver(tracker, {:snapshot, :not_a_pid, stamp(1, 4), entries(["z"])})

          {state, Tracker.get_state(rollcall, scope)}
        end,
        fn {state, new_state}, trace ->
          assert new_state == state
          expect_events(trace, @message, scope, 1)

          dropped = expect_events(trace, @dropped, scope, 2)
          assert Enum.all?(dropped, &(&1.reason == :malformed and &1.message_scope == scope and &1.node == nil))
        end
      )
    end

    test "emits a malformed event, not a wrong scope event, when the scope is also wrong", %{
      scope: scope,
      rollcall: rollcall
    } do
      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, "other-scope", :not_a_message)
          assert Process.alive?(tracker)
        end,
        fn trace ->
          assert [event] = expect_events(trace, @dropped, scope, 1)
          assert %{message_scope: "other-scope", node: nil, reason: :malformed} = event
        end
      )
    end
  end

  describe "a message from a known node" do
    test "the event holds the joins and the leaves of the change", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a", "b"])))
          deliver(tracker, diff(origin, stamp(1, 4), 3, entries(["c"]), ["a"]))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert refs(peers[@node_a]) == ["b", "c"]

          [_first, second] = expect_events(trace, @message, scope, 2)
          assert %{node: @node_a, joins: ["c"], leaves: ["a"], behind: false} = second
        end
      )
    end

    test "the event shows behind after a gap", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          deliver(tracker, diff(origin, stamp(1, 6), 5, entries(["b"]), []))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Peer.behind?(peers[@node_a])
          assert refs(peers[@node_a]) == ["a"]

          [_first, second] = expect_events(trace, @message, scope, 2)
          assert %{joins: [], leaves: [], behind: true} = second
        end
      )
    end

    test "two origins on one node share one record", %{scope: scope, rollcall: rollcall} do
      old_origin = remote_pid(@node_a, 1)
      new_origin = remote_pid(@node_a, 2)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(old_origin, stamp(1, 3), entries(["a"])))
          deliver(tracker, snapshot(new_origin, stamp(2, 0), entries(["b"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          assert refs(peers[@node_a]) == ["b"]
          assert Peer.origin(peers[@node_a]) == new_origin

          [_first, second] = expect_events(trace, @message, scope, 2)
          assert %{joins: ["b"], leaves: ["a"]} = second
        end
      )
    end

    test "a stale message from an old origin does not change the origin", %{scope: scope, rollcall: rollcall} do
      old_origin = remote_pid(@node_a, 1)
      new_origin = remote_pid(@node_a, 2)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(new_origin, stamp(2, 0), entries(["b"])))
          deliver(tracker, snapshot(old_origin, stamp(1, 3), entries(["a"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert refs(peers[@node_a]) == ["b"]
          assert Peer.origin(peers[@node_a]) == new_origin

          [_first, second] = expect_events(trace, @message, scope, 2)
          assert %{joins: [], leaves: []} = second
        end
      )
    end

    test "restarted peer with lower incarnation purges old replica and restores presence", %{
      scope: scope,
      rollcall: rollcall
    } do
      old_origin = remote_pid(@node_a, 1)
      new_origin = remote_pid(@node_a, 2)
      new_snapshot = snapshot(new_origin, stamp(1, 1), entries(["new"]))

      tracker = start_tracker(rollcall, scope, @threshold)
      deliver(tracker, snapshot(old_origin, stamp(2, 1), entries(["old"])))

      for _ <- 1..@threshold do
        deliver(tracker, new_snapshot)
        tick(tracker, 1)
      end

      deliver(tracker, new_snapshot)

      assert refs(peers(rollcall, scope)[@node_a]) == ["new"]
      assert Peer.origin(peers(rollcall, scope)[@node_a]) == new_origin
      assert [{"new", "key", %{}}] = Rollcall.state(rollcall, scope, "partition")
    end

    test "origins on two nodes get separate records", %{scope: scope, rollcall: rollcall} do
      origin_a = remote_pid(@node_a, 1)
      origin_b = remote_pid(@node_b, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin_a, stamp(1, 3), entries(["a"])))
          deliver(tracker, snapshot(origin_b, stamp(1, 3), entries(["b"])))
          peers(rollcall, scope)
        end,
        fn peers, _trace ->
          assert peers |> Map.keys() |> Enum.sort() == [@node_a, @node_b]
          assert refs(peers[@node_a]) == ["a"]
          assert refs(peers[@node_b]) == ["b"]
        end
      )
    end
  end

  describe "tick" do
    test "does nothing when the tracker has no peers", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          tick(tracker, @threshold)
          Process.alive?(tracker)
        end,
        fn alive?, trace ->
          assert alive?
          expect_events(trace, [@message, @purged], scope, 0)
        end
      )
    end

    test "deletes the record after the threshold and emits the leaves", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a", "b"])))
          tick(tracker, @threshold - 1)
          kept = peers(rollcall, scope)
          tick(tracker, 1)
          {kept, peers(rollcall, scope)}
        end,
        fn {kept, peers}, trace ->
          assert Map.keys(kept) == [@node_a]
          assert peers == %{}

          [event] = expect_events(trace, @purged, scope, 1)
          assert %{node: @node_a, joins: []} = event
          assert Enum.sort(event.leaves) == ["a", "b"]
        end
      )
    end

    test "a message restarts the count", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold - 1)
          deliver(tracker, snapshot(origin, stamp(1, 2), []))
          tick(tracker, @threshold - 1)
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          expect_events(trace, @purged, scope, 0)
        end
      )
    end

    test "a request from a known node restarts the count", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold - 1)
          deliver(tracker, request(origin))
          tick(tracker, @threshold - 1)
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_a]
          expect_events(trace, @purged, scope, 0)
        end
      )
    end

    test "counts each node on its own", %{scope: scope, rollcall: rollcall} do
      origin_a = remote_pid(@node_a, 1)
      origin_b = remote_pid(@node_b, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin_a, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold - 1)
          deliver(tracker, snapshot(origin_b, stamp(1, 3), entries(["b"])))
          tick(tracker, 1)
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert Map.keys(peers) == [@node_b]
          assert [%{node: @node_a, leaves: ["a"]}] = expect_events(trace, @purged, scope, 1)
        end
      )
    end

    test "a snapshot after a purge creates a new record even with the old stamp", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold)
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          peers(rollcall, scope)
        end,
        fn peers, trace ->
          assert refs(peers[@node_a]) == ["a"]

          [_first, second] = expect_events(trace, @message, scope, 2)
          assert %{joins: ["a"], leaves: []} = second
        end
      )
    end

    test "a purge does not change the local entries or the version", %{scope: scope, rollcall: rollcall} do
      origin = remote_pid(@node_a, 1)

      check_trace(
        fn ->
          tracker = start_tracker(rollcall, scope, @threshold)
          {:ok, ref} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{})
          deliver(tracker, snapshot(origin, stamp(1, 3), entries(["a"])))
          tick(tracker, @threshold)
          {ref, Tracker.get_state(rollcall, scope)}
        end,
        fn {ref, state}, _trace ->
          assert state.version == 1
          assert Local.ids(state.local) == [{"partition", ref}]
          assert state.peers == %{}
        end
      )
    end
  end

  defp entries(refs) do
    Enum.map(refs, &wire_entry("partition", &1, "key", %{}))
  end

  # Delivers `message` with the scope of the tracker, as a sender does.
  defp deliver(tracker, message) do
    deliver(tracker, :sys.get_state(tracker).scope, message)
  end

  defp deliver(tracker, scope, message) do
    send(tracker, {:deliver, scope, message})
    sync(tracker)
  end

  defp tick(tracker, times) do
    for _ <- 1..times, do: send(tracker, :tick)
    sync(tracker)
  end

  # A call returns after the tracker handled every earlier message.
  defp sync(tracker) do
    :sys.get_state(tracker)
    :ok
  end

  defp peers(rollcall, scope), do: Tracker.get_state(rollcall, scope).peers
end
