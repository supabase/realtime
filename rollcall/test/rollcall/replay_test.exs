defmodule Rollcall.ReplayTest do
  # Each test runs a scenario on trackers with the in-memory network and writes the trace
  # to tla/traces/<name>/TraceData.tla. The task `mise run replay` checks each trace against
  # the model. See tla/REPLAY.md.
  #
  # The tests do not assert on the trace. The check is that the model accepts it.
  #
  # The trace collector is global. Tests that use it cannot run concurrently.
  use Rollcall.Case, async: false
  use Rollcall.TraceHelpers

  import Rollcall.NetworkHelpers

  alias Rollcall.TraceExport
  alias Rollcall.Transport.InMemory.Network

  @moduletag :replay

  @node_a :a@host
  @node_b :b@host

  @traces_dir Path.expand("../../tla/traces", __DIR__)

  setup %{scope: scope} do
    {:ok, network: start_network(), scope: scope}
  end

  test "s1_track_and_untrack: two nodes track and untrack", %{scope: scope, network: network} do
    export_trace("s1_track_and_untrack", scope, fn ->
      a = start_node(scope, network, @node_a)
      b = start_node(scope, network, @node_b)
      quiesce([a, b])

      client = start_client()
      track(a, client, "partition", "key_a", %{})
      tick_round([a, b])

      track(b, client, "partition", "key_b", %{})
      tick_round([a, b])

      untrack(a, client, "partition", "key_a")
      tick_round([a, b])
      tick_round([a, b])

      [{a, :a}, {b, :b}]
    end)
  end

  # A lost diff leaves the peer behind. The peer requests a snapshot, and the reply is overtaken by
  # a change. The next tick sends the targeted snapshot.
  test "s2_lost_diff_request_and_targeted_snapshot", %{scope: scope, network: network} do
    export_trace("s2_lost_diff_request_and_targeted_snapshot", scope, fn ->
      a = start_node(scope, network, @node_a)
      b = start_node(scope, network, @node_b)
      quiesce([a, b])

      client = start_client()
      track(a, client, "partition", "key_1", %{})
      tick_round([a, b])

      # The diff of this period does not reach b.
      track(a, client, "partition", "key_2", %{})
      Network.drop_from(network, @node_a, 1)
      tick_round([a, b])

      # The diff of this period starts at a version that b does not hold. b is behind.
      tick_round([a, b])

      # b requests a snapshot. a changes after its tick and before it replies.
      tick_round_with([a, b], a, fn -> track(a, client, "partition", "key_3", %{}) end)

      # The reply is at version 3. a changes again, so the next diff does not apply at b.
      track(a, client, "partition", "key_4", %{})
      tick_round([a, b])
      tick_round([a, b])

      [{a, :a}, {b, :b}]
    end)
  end

  # A tracker stops with no entry and sends the goodbye. A new tracker starts on the same node.
  test "s3_stop_and_restart", %{scope: scope, network: network} do
    export_trace("s3_stop_and_restart", scope, fn ->
      a = start_node(scope, network, @node_a)
      b = start_node(scope, network, @node_b)
      quiesce([a, b])

      client = start_client()
      track(b, client, "partition", "key_1", %{})
      tick_round([a, b])
      untrack(b, client, "partition", "key_1")
      tick_round([a, b])

      stop_node({scope, @node_b})
      quiesce([a])
      tick_round([a])

      old_b = b
      b = start_node(scope, network, @node_b, id: {scope, :b_restarted})
      quiesce([a, b])
      track(b, client, "partition", "key_2", %{})
      tick_round([a, b])
      tick_round([a, b])

      [{a, :a}, {old_b, :b}, {b, :b}]
    end)
  end

  # A tracker dies and sends no goodbye. The peer purges its entries after the silence threshold.
  test "s4_kill_and_purge", %{scope: scope, network: network} do
    export_trace(
      "s4_kill_and_purge",
      scope,
      fn ->
        a = start_node(scope, network, @node_a, silence_threshold: 3)
        b = start_node(scope, network, @node_b, silence_threshold: 3)
        quiesce([a, b])

        track(b, start_client(), "partition", "key_1", %{})
        tick_round([a, b])
        tick_round([a, b])

        kill_node(b)
        tick_round([a])
        tick_round([a])
        tick_round([a])
        tick_round([a])

        [{a, :a}, {b, :b}]
      end,
      silence_threshold: 3
    )
  end

  # A track call for a key that the tracker holds replaces the entry. It is one change. An untrack
  # call that matches no entry changes nothing.
  test "s5_replace_entry", %{scope: scope, network: network} do
    export_trace("s5_replace_entry", scope, fn ->
      a = start_node(scope, network, @node_a)
      b = start_node(scope, network, @node_b)
      quiesce([a, b])

      client = start_client()
      track(a, client, "partition", "key", %{value: 1})
      tick_round([a, b])

      track(a, client, "partition", "key", %{value: 2})
      untrack(a, client, "partition", "missing")
      tick_round([a, b])
      tick_round([a, b])

      [{a, :a}, {b, :b}]
    end)
  end

  # Runs `scenario`, which returns a list of `{pid, :a | :b}`: each tracker that the scenario
  # started, with the name of its node. Writes the trace to the directory of the scenario.
  defp export_trace(name, scope, scenario, opts \\ []) do
    check_trace(
      scenario,
      fn trackers, trace ->
        nodes = Map.new(trackers, fn {pid, key} -> {pid, fake_node(key)} end)
        dir = Path.join(@traces_dir, name)
        File.rm_rf!(dir)
        TraceExport.write!(Path.join(dir, "TraceData.tla"), trace, nodes, [scope: scope] ++ opts)
      end
    )
  end

  defp fake_node(:a), do: @node_a
  defp fake_node(:b), do: @node_b
end
