defmodule Rollcall.TrackerPublishTest do
  use Rollcall.Case, async: true

  import Rollcall.NetworkHelpers
  import Rollcall.Tracker.Messages, only: [diff: 5, snapshot: 3, stamp: 2, wire_entry: 4]
  import Rollcall.TrackerHelpers, only: [remote_pid: 2]

  alias Rollcall.Tracker
  alias Rollcall.Transport.PublishProbe

  @node_a :a@host
  @probe :probe@host

  # A transport that waits in `publish/3` and then sends `{:published, partition, diff}` to the
  # `:to` pid. Diffs wait for the transport while the tracker commits more changes.
  defmodule SlowPublish do
    @moduledoc false
    @behaviour Rollcall.Transport

    alias Rollcall.Transport.PassThrough

    @impl true
    def init(_scope, opts), do: {:ok, %{to: Keyword.fetch!(opts, :to), delay_ms: Keyword.fetch!(opts, :delay_ms)}}

    @impl true
    def heartbeat(_state, _message), do: :ok

    @impl true
    def send_to(_state, _node, _message), do: :ok

    @impl true
    def publish(%{to: to, delay_ms: delay_ms}, partition, diff) do
      Process.sleep(delay_ms)
      send(to, {:published, partition, diff})
      :ok
    end

    @impl true
    defdelegate unwrap(state, raw), to: PassThrough
  end

  # A transport whose `publish/3` returns `:error`.
  defmodule FailingPublish do
    @moduledoc false
    @behaviour Rollcall.Transport

    alias Rollcall.Transport.PassThrough

    @impl true
    def init(_scope, _opts), do: {:ok, nil}

    @impl true
    def heartbeat(_state, _message), do: :ok

    @impl true
    def send_to(_state, _node, _message), do: :ok

    @impl true
    def publish(_state, _partition, _diff), do: :error

    @impl true
    defdelegate unwrap(state, raw), to: PassThrough
  end

  setup %{scope: scope} do
    network = start_network()
    tracker = start_node(scope, network, @node_a, silence_threshold: 2)
    :ok = subscribe(network, scope, @node_a, "p1")
    :ok = subscribe(network, scope, @node_a, "p2")

    {:ok, network: network, tracker: tracker}
  end

  describe "a local change" do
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
    test "publishes no diff", %{tracker: tracker, scope: scope, network: network} do
      probe = join_probe(network, scope, @probe)
      send_from_probe(probe, snapshot(self(), stamp(1, 1), [wire_entry("p1", "a", "k1", %{})]))
      receive_diff("p1")

      untrack(tracker, start_client(), "p1", "missing")
      send_from_probe(probe, snapshot(self(), stamp(1, 2), [wire_entry("p1", "a", "k1", %{})]))
      tick(tracker, 1)

      refute_receive {:rollcall_diff, _, _, _}, 100
    end

    test "sends nothing to the publisher", %{tracker: tracker, scope: scope, network: network} do
      probe = join_probe(network, scope, @probe)
      publisher = publisher(scope)
      :erlang.trace(publisher, true, [:receive])

      # A peer with no entry, then its purge. A node that only has subscribers sends such heartbeats.
      send_from_probe(probe, snapshot(self(), stamp(1, 1), []))
      untrack(tracker, start_client(), "p1", "missing")
      assert peer(tracker, @probe) != nil
      tick(tracker, 2)
      assert peer(tracker, @probe) == nil

      refute_receive {:trace, ^publisher, :receive, _message}, 100
    end
  end

  describe "the order" do
    test "the view holds the change when the tracker publishes the diff", %{scope: scope, rollcall: rollcall} do
      tracker =
        start_supervised!(
          {Tracker,
           {scope,
            name: rollcall, heartbeat_period_in_ms: :manual, transport: {PublishProbe, to: self(), rollcall: rollcall}}}
        )

      {:ok, ref} = Rollcall.track(rollcall, self(), scope, "p1", "key", %{})
      assert_receive {:published, "p1", {[{^ref, "key", %{}}], []}, [{^ref, "key", %{}}]}

      :ok = Rollcall.untrack(rollcall, self(), scope, "p1", "key")
      assert_receive {:published, "p1", {[], [{^ref, "key", %{}}]}, []}

      origin = remote_pid(@node_a, 1)
      send(tracker, {:deliver, scope, snapshot(origin, stamp(1, 1), [wire_entry("p1", "a", "k", %{})])})
      assert_receive {:published, "p1", {[{"a", "k", %{}}], []}, [{"a", "k", %{}}]}
    end

    test "the transport gets the diffs in the order of the changes while earlier diffs wait", %{
      scope: scope,
      rollcall: rollcall
    } do
      tracker =
        start_supervised!(
          {Tracker,
           {scope, name: rollcall, heartbeat_period_in_ms: :manual, transport: {SlowPublish, to: self(), delay_ms: 20}}}
        )

      origin = remote_pid(@node_a, 1)
      client = start_client()
      other = start_client()

      r1 = track(tracker, client, "p1", "key", %{n: 1})
      send(tracker, {:deliver, scope, snapshot(origin, stamp(1, 1), [wire_entry("p1", "a", "peer_key", %{})])})
      r2 = track(tracker, client, "p1", "key", %{n: 2})
      send(tracker, {:deliver, scope, diff(origin, stamp(1, 2), 1, [], ["a"])})
      untrack(tracker, client, "p1", "key")
      r3 = track(tracker, other, "p1", "other_key", %{})
      # The exit is the last change. Its `:DOWN` message has no defined order against a later
      # message from the test.
      Process.exit(other, :kill)

      assert [
               {[{^r1, "key", %{n: 1}}], []},
               {[{"a", "peer_key", %{}}], []},
               {[{^r2, "key", %{n: 2}}], [{^r1, "key", %{n: 1}}]},
               {[], [{"a", "peer_key", %{}}]},
               {[], [{^r2, "key", %{n: 2}}]},
               {[{^r3, "other_key", %{}}], []},
               {[], [{^r3, "other_key", %{}}]}
             ] = for(_ <- 1..7, do: receive_published("p1"))
    end
  end

  describe "a publish that does not return :ok" do
    @tag :capture_log
    test "stops the tracker", %{scope: scope, rollcall: rollcall} do
      tracker =
        start_supervised!(
          {Tracker, {scope, name: rollcall, heartbeat_period_in_ms: :manual, transport: {FailingPublish, []}}}
        )

      monitor = Process.monitor(tracker)
      client = start_client()

      # The call can exit when the tracker stops, so it runs in its own process.
      spawn(fn -> track(tracker, client, "p1", "key") end)

      assert_receive {:DOWN, ^monitor, :process, ^tracker, reason}
      refute reason == :normal
    end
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
