defmodule Rollcall.Tracker.PublisherTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Rollcall.MockTransportHelpers, only: [private_mock_transport: 1, script_publish: 1]
  import Rollcall.RefHelpers

  alias Rollcall.Tracker.CommittedChanges
  alias Rollcall.Tracker.Publisher

  setup :private_mock_transport

  setup do
    script_publish(to: self())
  end

  # The test process is the tracker of the publisher. A test sends changes with
  # `Publisher.publish_changes/3`, as the tracker does. The transport sends each diff that the
  # publisher publishes to the test process.
  #
  # The tests check when each diff arrives. A timer never fires early, so the tests check lower
  # bounds with a small margin for the time in milliseconds. The upper bounds are wide.

  @window_ms 300
  # The time that a test waits for a diff that the publisher publishes at once.
  @at_once_ms 150
  # The margin for a lower bound. A time in milliseconds can lose up to 1 ms on each side.
  @margin_ms 5

  describe "a change after a quiet period" do
    test "the first change publishes at once" do
      publisher = start_publisher(@window_ms, 100)

      publish(publisher, joins: [{"p1", "a", "k1"}])

      assert_receive {:published, "p1", {[{"a", "k1", %{}}], []}}, @at_once_ms
    end

    # The last publish before the quiet period is a held change, so the publisher had a timer. A
    # timer that runs on when nothing is held must not delay the next change.
    test "a change after more than the window since the last publish publishes at once" do
      publisher = start_publisher(@window_ms, 100)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")
      publish(publisher, joins: [{"p1", "b", "k2"}])
      receive_published("p1")

      Process.sleep(@window_ms + 50)
      publish(publisher, joins: [{"p1", "c", "k3"}])

      assert_receive {:published, "p1", {[{"c", "k3", %{}}], []}}, @at_once_ms
    end
  end

  describe "changes within the window of the last publish" do
    # The deadline from the last publish is `@window_ms` after the first diff. A deadline from the
    # second change is at `sent_ms + @window_ms` or later.
    test "come out when the window since the last publish ends" do
      publisher = start_publisher(@window_ms, 100)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      first = receive_published("p1")

      sent_ms = div(@window_ms, 2)
      Process.sleep(sent_ms)
      publish(publisher, joins: [{"p1", "b", "k2"}])
      second = receive_published("p1")
      waited_ms = second.at - first.at

      assert second.diff == {[{"b", "k2", %{}}], []}
      assert waited_ms >= @window_ms - @margin_ms
      assert waited_ms < sent_ms + @window_ms
    end

    test "come out as one diff for each partition" do
      publisher = start_publisher(@window_ms, 100)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")

      publish(publisher, joins: [{"p1", "b", "k2"}], leaves: [{"p1", "a", "k1"}])
      publish(publisher, joins: [{"p1", "c", "k3"}, {"p2", "d", "k4"}])
      publish(publisher, joins: [{"p2", "e", "k5"}])

      assert sorted(receive_published("p1").diff) == {[{"b", "k2", %{}}, {"c", "k3", %{}}], [{"a", "k1", %{}}]}
      assert sorted(receive_published("p2").diff) == {[{"d", "k4", %{}}, {"e", "k5", %{}}], []}
      refute_receive {:published, _partition, _diff}, 100
    end

    # A client that did not get the join has no entry for the leave to remove. A client that got
    # the join of the ref in an earlier diff needs the leave.
    test "a join and a leave of one ref come out as the leave" do
      publisher = start_publisher(@window_ms, 100)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")

      publish(publisher, joins: [{"p1", "b", "k2"}])
      publish(publisher, leaves: [{"p1", "b", "k2"}])

      assert receive_published("p1").diff == {[], [{"b", "k2", %{}}]}
    end
  end

  describe "held entries that reach the maximum" do
    # The held changes are 2 and the entries are 3. A maximum that counts changes holds them.
    test "publish at once" do
      publisher = start_publisher(@window_ms, 3)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")

      publish(publisher, joins: [{"p1", "b", "k2"}, {"p1", "c", "k3"}])
      publish(publisher, joins: [{"p1", "d", "k4"}])

      assert_receive {:published, "p1", diff}, @at_once_ms
      assert sorted(diff) == {[{"b", "k2", %{}}, {"c", "k3", %{}}, {"d", "k4", %{}}], []}
    end

    # The held change before the publish at the maximum sets a deadline at 300 ms. The publish at
    # the maximum comes at 150 ms, so the next deadline is at 450 ms. The old deadline comes
    # inside the new window.
    test "start a new window, and the deadline from before has no effect" do
      publisher = start_publisher(@window_ms, 2)
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")
      publish(publisher, joins: [{"p1", "b", "k2"}])

      Process.sleep(div(@window_ms, 2))
      publish(publisher, joins: [{"p1", "c", "k3"}])
      full = receive_published("p1")
      publish(publisher, joins: [{"p1", "d", "k4"}])

      assert sorted(full.diff) == {[{"b", "k2", %{}}, {"c", "k3", %{}}], []}
      refute_receive {:published, _partition, _diff}, @window_ms - 50
      next = receive_published("p1")
      assert next.diff == {[{"d", "k4", %{}}], []}
      assert next.at - full.at >= @window_ms - @margin_ms
    end
  end

  describe "telemetry" do
    setup do
      id = {__MODULE__, make_ref()}
      events = [Rollcall.Metrics.tracker_changes(), Rollcall.Metrics.tracker_publish()]
      :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, %{pid: self()})
      on_exit(fn -> :telemetry.detach(id) end)
    end

    # The publisher sends a changes event when it gets the changes, and a publish event when it
    # publishes a diff. The held changes have more than one source, and one of them has two
    # partitions. The changes of the peer wait for most of the window.
    test "a changes event for each change, and a publish event for each diff" do
      scope = unique_scope()
      publisher = start_publisher(@window_ms, 100, scope)
      changes_event = Rollcall.Metrics.tracker_changes()
      publish_event = Rollcall.Metrics.tracker_publish()
      publish(publisher, joins: [{"p1", "a", "k1"}])
      receive_published("p1")

      publish(publisher, joins: [{"p1", "b", "k2"}, {"p2", "c", "k3"}], source: :peer)
      publish(publisher, leaves: [{"p1", "a", "k1"}], source: :purge)
      receive_published("p1")
      receive_published("p2")

      assert_received {:telemetry, ^changes_event, %{entries: 1}, %{scope: ^scope, source: :local}}
      assert_received {:telemetry, ^changes_event, %{entries: 2}, %{scope: ^scope, source: :peer}}
      assert_received {:telemetry, ^changes_event, %{entries: 1}, %{scope: ^scope, source: :purge}}

      publishes =
        for {:telemetry, ^publish_event, measurements, %{scope: ^scope} = metadata} <- flush_messages(),
            do: {measurements, metadata}

      assert [{first, _}, {held_1, _}, {held_2, _}] = publishes
      assert Enum.all?(publishes, fn {_measurements, metadata} -> metadata == %{scope: scope} end)
      assert first.entries == 1
      assert first.longest_wait |> ms() < @window_ms
      assert Enum.sort([held_1.entries, held_2.entries]) == [1, 2]
      assert held_1.longest_wait |> ms() >= @window_ms - 50
      assert held_2.longest_wait |> ms() >= @window_ms - 50
      assert Enum.all?(publishes, fn {measurements, _metadata} -> is_integer(measurements.duration) end)
    end
  end

  def handle_event(event, measurements, metadata, %{pid: pid}) do
    send(pid, {:telemetry, event, measurements, metadata})
  end

  describe "any sequence of changes" do
    @property_window_ms 5

    # The model is `{entries, left}`, two maps keyed by partition. `entries` holds the entries now,
    # as `%{ref => key}`. `left` holds the entries that left, as a list of `{ref, key}` with the
    # last to leave first, so a ref can join again. A client
    # applies the joins of a diff, then its leaves. The publisher waits for no change after the last
    # one.
    property "a client that applies each diff ends with the entries of the changes" do
      check all(steps <- list_of(step(), max_length: 30), max_entries <- integer(1..6), max_runs: 50) do
        {:ok, publisher} = start_unsupervised_publisher(@property_window_ms, max_entries)

        {entries, _left} =
          Enum.reduce(steps, {%{}, %{}}, fn {operation, gap_ms}, model ->
            {changes, model} = apply_operation(model, operation)
            if changes.joins != [] or changes.leaves != [], do: Publisher.publish_changes(publisher, changes, :local)
            Process.sleep(gap_ms)
            model
          end)

        client = receive_all(%{})
        GenServer.stop(publisher)

        assert without_empty(client) == without_empty(entries)
      end
    end
  end

  defp without_empty(partitions), do: Map.reject(partitions, fn {_partition, entries} -> entries == %{} end)

  defp step do
    operation =
      one_of([
        tuple({constant(:track), member_of(["p1", "p2"]), member_of(["k1", "k2", "k3"])}),
        tuple({constant(:untrack), member_of(["p1", "p2"]), member_of(["k1", "k2", "k3"])}),
        tuple({constant(:rejoin), member_of(["p1", "p2"]), non_negative_integer()})
      ])

    # Most changes come at once, so most of them are held in the same window.
    gap_ms = frequency([{3, constant(0)}, {1, integer(0..(@property_window_ms * 2))}])

    tuple({operation, gap_ms})
  end

  # A track of a key that has an entry replaces it, so the changes have the leave of the old ref
  # and the join of the new ref.
  defp apply_operation({entries, left}, {:track, partition, key}) do
    ref = unique_ref()
    {leaves, entries, left} = leave_key(entries, left, partition, key)
    entries = Map.update(entries, partition, %{ref => key}, &Map.put(&1, ref, key))

    {%CommittedChanges{joins: [{partition, ref, key, %{}}], leaves: leaves}, {entries, left}}
  end

  defp apply_operation({entries, left}, {:untrack, partition, key}) do
    {leaves, entries, left} = leave_key(entries, left, partition, key)

    {%CommittedChanges{joins: [], leaves: leaves}, {entries, left}}
  end

  # A ref of a peer that left joins again, as when a peer comes back after a purge. `index` picks
  # one of the refs that left the partition. Index 0 is the ref that left last, so the leave and
  # the join are often in the same window. A partition with no such ref has no change.
  defp apply_operation({entries, left}, {:rejoin, partition, index}) do
    case Map.get(left, partition, []) do
      [] ->
        {%CommittedChanges{joins: [], leaves: []}, {entries, left}}

      refs ->
        {ref, key} = Enum.at(refs, rem(index, length(refs)))
        entries = Map.update(entries, partition, %{ref => key}, &Map.put(&1, ref, key))
        left = Map.put(left, partition, List.keydelete(refs, ref, 0))

        {%CommittedChanges{joins: [{partition, ref, key, %{}}], leaves: []}, {entries, left}}
    end
  end

  # The leaves of each entry of `key` in the partition. The entries move from `entries` to the
  # front of `left`.
  defp leave_key(entries, left, partition, key) do
    {gone, kept} = entries |> Map.get(partition, %{}) |> Map.split_with(fn {_ref, k} -> k == key end)
    leaves = for {ref, ^key} <- gone, do: {partition, ref, key, %{}}
    left = Map.update(left, partition, Map.to_list(gone), &(Map.to_list(gone) ++ &1))

    {leaves, Map.put(entries, partition, kept), left}
  end

  defp receive_all(client) do
    receive do
      {:published, partition, {joins, leaves}} ->
        entries = Map.get(client, partition, %{})
        entries = Enum.reduce(joins, entries, fn {ref, key, _meta}, acc -> Map.put(acc, ref, key) end)
        entries = Enum.reduce(leaves, entries, fn {ref, _key, _meta}, acc -> Map.delete(acc, ref) end)
        receive_all(Map.put(client, partition, entries))
    after
      @property_window_ms * 10 -> client
    end
  end

  # The publisher calls the mock transport in its own process. The test allows the process before
  # the first change. The publisher does not call the transport while it starts.
  defp start_publisher(window_ms, max_entries, scope \\ unique_scope()) do
    publisher = start_supervised!({Publisher, args(window_ms, max_entries, scope)})
    Mox.allow(Rollcall.MockTransport, self(), publisher)
    publisher
  end

  # A property starts a publisher for each run. The test process stops it at the end of the run.
  defp start_unsupervised_publisher(window_ms, max_entries) do
    {:ok, publisher} = Publisher.start_link(args(window_ms, max_entries, unique_scope()))
    Mox.allow(Rollcall.MockTransport, self(), publisher)
    {:ok, publisher}
  end

  # The telemetry handler gets the events of each test in this module, so a test matches the
  # events of its own scope.
  defp unique_scope, do: "scope-#{System.unique_integer([:positive])}"

  defp args(window_ms, max_entries, scope) do
    {:ok, transport_state} = Rollcall.MockTransport.init(scope, [])

    %{
      scope: scope,
      tracker: self(),
      transport_module: Rollcall.MockTransport,
      transport_state: transport_state,
      window_ms: window_ms,
      max_entries: max_entries
    }
  end

  defp publish(publisher, opts) do
    changes = %CommittedChanges{
      joins: for({partition, ref, key} <- Keyword.get(opts, :joins, []), do: {partition, ref, key, %{}}),
      leaves: for({partition, ref, key} <- Keyword.get(opts, :leaves, []), do: {partition, ref, key, %{}})
    }

    Publisher.publish_changes(publisher, changes, Keyword.get(opts, :source, :local))
  end

  defp flush_messages do
    receive do
      message -> [message | flush_messages()]
    after
      0 -> []
    end
  end

  defp ms(native), do: System.convert_time_unit(native, :native, :millisecond)

  # Returns the diff and the time in milliseconds when it arrived.
  defp receive_published(partition) do
    receive do
      {:published, ^partition, diff} -> %{diff: diff, at: System.monotonic_time(:millisecond)}
    after
      1_000 -> flunk("No diff for the partition #{inspect(partition)} within 1000 ms")
    end
  end

  # The order of the entries in a diff is not defined.
  defp sorted({joins, leaves}), do: {Enum.sort(joins), Enum.sort(leaves)}
end
