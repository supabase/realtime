defmodule Rollcall.LinkTest do
  use Rollcall.Case, async: true

  alias Rollcall.Tracker

  # The tracker always monitors a process that has an entry. The option `link: true` of
  # `Rollcall.track/7` also links the tracker to the process, so a tracker crash stops the process.
  # The callers here do not trap exits.

  describe "a tracker crash" do
    test "leaves a process that tracked without the option running", %{scope: scope, rollcall: rollcall} do
      caller = start_caller()
      monitor = Process.monitor(caller)
      track(rollcall, scope, caller, "k1")

      kill_tracker(rollcall, scope)

      refute_receive {:DOWN, ^monitor, :process, ^caller, _}
    end

    test "stops a process that links on its second track call", %{scope: scope, rollcall: rollcall} do
      caller = start_caller()
      monitor = Process.monitor(caller)
      track(rollcall, scope, caller, "k1")
      track(rollcall, scope, caller, "k2", link: true)

      kill_tracker(rollcall, scope)

      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    end

    test "stops a process that tracks again without the option after it linked", %{scope: scope, rollcall: rollcall} do
      caller = start_caller()
      monitor = Process.monitor(caller)
      track(rollcall, scope, caller, "k1", link: true)
      track(rollcall, scope, caller, "k2")

      kill_tracker(rollcall, scope)

      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    end
  end

  describe "an untrack" do
    test "of the last entry unlinks the process", %{scope: scope, rollcall: rollcall} do
      caller = start_caller()
      monitor = Process.monitor(caller)
      track(rollcall, scope, caller, "k1", link: true)
      :ok = Rollcall.untrack(rollcall, caller, scope, "partition", "k1")

      kill_tracker(rollcall, scope)

      refute_receive {:DOWN, ^monitor, :process, ^caller, _}
    end

    test "of one of two entries keeps the link", %{scope: scope, rollcall: rollcall} do
      caller = start_caller()
      monitor = Process.monitor(caller)
      track(rollcall, scope, caller, "k1", link: true)
      track(rollcall, scope, caller, "k2", link: true)
      :ok = Rollcall.untrack(rollcall, caller, scope, "partition", "k1")

      kill_tracker(rollcall, scope)

      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    end
  end

  describe "a tracker crash during a call" do
    setup %{scope: scope, rollcall: rollcall} do
      :ok = Rollcall.ensure_started(rollcall, scope)
      tracker = Tracker.whereis(rollcall, scope)
      :ok = :sys.suspend(tracker)

      {:ok, tracker: tracker}
    end

    test "exits the caller of track with the crash reason and starts no tracker", %{
      scope: scope,
      rollcall: rollcall,
      tracker: tracker
    } do
      {caller, monitor} = spawn_monitor(fn -> Rollcall.track(rollcall, self(), scope, "partition", "k1", %{}) end)
      wait_for_call(tracker)

      Process.exit(tracker, :kill)

      assert_receive {:DOWN, ^monitor, :process, ^caller, {:killed, {GenServer, :call, _}}}
      assert Tracker.whereis(rollcall, scope) == nil
    end
  end

  defp start_caller, do: spawn(fn -> Process.sleep(:infinity) end)

  defp track(rollcall, scope, caller, key, opts \\ []) do
    {:ok, _ref} = Rollcall.track(rollcall, caller, scope, "partition", key, %{}, opts)
  end

  # Kills the tracker and waits until it is gone.
  defp kill_tracker(rollcall, scope) do
    tracker = Tracker.whereis(rollcall, scope)
    monitor = Process.monitor(tracker)
    Process.exit(tracker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tracker, :killed}
  end

  # A suspended tracker keeps the call in its mailbox. Wait until the call is there.
  defp wait_for_call(tracker) do
    assert eventually(fn -> match?({:message_queue_len, n} when n > 0, Process.info(tracker, :message_queue_len)) end)
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end
end
