defmodule Rollcall.TrackerTraceTest do
  # The trace collector is global. Tests that use it cannot run concurrently.
  use Rollcall.Case, async: false
  use Rollcall.TraceHelpers

  # Each track and each untrack emits one event. The event holds the refs of the
  # joins and the leaves of the change, and the version after the change.

  describe "track" do
    test "emits an event with the new entry as a join", %{scope: scope, rollcall: rollcall} do
      pid = self()

      check_trace(
        fn ->
          {:ok, ref} = Rollcall.track(rollcall, pid, scope, "partition", "key", %{})
          ref
        end,
        fn ref, trace ->
          assert [event] = events(trace, :rollcall_tracker_track, scope)

          assert %{
                   pid: ^pid,
                   partition: "partition",
                   key: "key",
                   joins: [^ref],
                   leaves: [],
                   version: 1
                 } = event
        end
      )
    end

    test "emits an event with the old entry as a leave when the key is tracked again", %{
      scope: scope,
      rollcall: rollcall
    } do
      check_trace(
        fn ->
          {:ok, ref_1} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{a: 1})
          {:ok, ref_2} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{a: 2})
          {ref_1, ref_2}
        end,
        fn {ref_1, ref_2}, trace ->
          assert [_first, second] = events(trace, :rollcall_tracker_track, scope)
          assert %{joins: [^ref_2], leaves: [^ref_1], version: 2} = second
        end
      )
    end

    test "emits an event with a leave when the meta is the same", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn ->
          {:ok, ref_1} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{a: 1})
          {:ok, ref_2} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{a: 1})
          {ref_1, ref_2}
        end,
        fn {ref_1, ref_2}, trace ->
          assert [_first, second] = events(trace, :rollcall_tracker_track, scope)
          assert %{joins: [^ref_2], leaves: [^ref_1]} = second
        end
      )
    end

    test "emits one event for each track, in order", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn ->
          for n <- 1..3 do
            {:ok, ref} = Rollcall.track(rollcall, self(), scope, "partition", "key_#{n}", %{})
            ref
          end
        end,
        fn refs, trace ->
          events = events(trace, :rollcall_tracker_track, scope)

          assert Enum.map(events, & &1.version) == [1, 2, 3]
          assert Enum.flat_map(events, & &1.joins) == refs
        end
      )
    end
  end

  describe "untrack" do
    test "emits an event with the removed entry as a leave", %{scope: scope, rollcall: rollcall} do
      pid = self()

      check_trace(
        fn ->
          {:ok, ref} = Rollcall.track(rollcall, pid, scope, "partition", "key", %{})
          :ok = Rollcall.untrack(rollcall, pid, scope, "partition", "key")
          ref
        end,
        fn ref, trace ->
          assert [event] = events(trace, :rollcall_tracker_untrack, scope)

          assert %{
                   pid: ^pid,
                   partition: "partition",
                   key: "key",
                   joins: [],
                   leaves: [^ref],
                   version: 2
                 } = event
        end
      )
    end

    test "emits an event with no leave and an unchanged version when no entry matches", %{
      scope: scope,
      rollcall: rollcall
    } do
      check_trace(
        fn ->
          {:ok, _ref} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{})
          :ok = Rollcall.untrack(rollcall, self(), scope, "partition", "other_key")
        end,
        fn _result, trace ->
          assert [%{joins: [], leaves: [], version: 1}] =
                   events(trace, :rollcall_tracker_untrack, scope)
        end
      )
    end

    test "emits its event after the event of the track", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn ->
          {:ok, _ref} = Rollcall.track(rollcall, self(), scope, "partition", "key", %{})
          :ok = Rollcall.untrack(rollcall, self(), scope, "partition", "key")
        end,
        fn _result, trace ->
          kinds = [:rollcall_tracker_track, :rollcall_tracker_untrack]

          assert [%{"$kind": :rollcall_tracker_track}, %{"$kind": :rollcall_tracker_untrack}] =
                   events(trace, kinds, scope)
        end
      )
    end

    test "emits no event when no tracker runs", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn -> :ok = Rollcall.untrack(rollcall, self(), scope, "partition", "key") end,
        fn _result, trace ->
          assert [] = events(trace, :rollcall_tracker_untrack, scope)
        end
      )
    end
  end

  describe "publish" do
    test "emits an event for each published diff", %{scope: scope, rollcall: rollcall} do
      check_trace(
        fn ->
          {:ok, ref_1} = Rollcall.track(rollcall, self(), scope, "p1", "key", %{})

          # The diffs are published after the call returns.
          wait_for_event %{"$kind": :rollcall_tracker_published, scope: ^scope, leaves: [_]} do
            :ok = Rollcall.untrack(rollcall, self(), scope, "p1", "key")
          end

          ref_1
        end,
        fn ref, trace ->
          assert [
                   %{partition: "p1", joins: [^ref], leaves: []},
                   %{partition: "p1", joins: [], leaves: [^ref]}
                 ] = events(trace, :rollcall_tracker_published, scope)
        end
      )
    end
  end
end
