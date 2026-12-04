defmodule Rollcall.Tracker.Publisher do
  @moduledoc """
  The process that publishes the changes of one tracker to the subscribers on
  this node. See "Publisher" in `Rollcall.Tracker`.
  """
  alias Rollcall.Metrics
  alias Rollcall.Tracker.CommittedChanges

  use GenServer
  use Snabbkaffex, only: :trace

  @typedoc "The cause of a change. See `Rollcall.Metrics.tracker_publish/0`."
  @type source :: :local | :peer | :purge

  @type args :: %{
          scope: Rollcall.scope(),
          tracker: pid(),
          transport_module: module(),
          transport_state: term(),
          max_entries: pos_integer(),
          window_ms: pos_integer() | -1,
          changes: CommittedChanges.t(),
          last_flush: integer() | nil,
          timer_ref: reference(),
          oldest_change_in_buffer: integer()
        }

  @doc """
  Starts the publisher of `tracker` and links it to the caller. Call it from
  the tracker.
  """
  @spec start_link(args()) :: GenServer.on_start()
  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  @doc """
  Sends `changes` to the publisher. The function returns at once.
  """
  @spec publish_changes(pid(), CommittedChanges.t(), source()) :: :ok
  def publish_changes(server, %CommittedChanges{} = changes, source) do
    GenServer.cast(server, {:publish, changes, source, System.monotonic_time()})
  end

  @impl true
  def init(%{
        scope: scope,
        tracker: tracker,
        transport_module: transport_module,
        transport_state: transport_state,
        window_ms: window_ms,
        max_entries: max_entries
      }) do
    Process.set_label({:rollcall_publisher, scope})

    Process.monitor(tracker)

    {:ok,
     %{
       scope: scope,
       tracker: tracker,
       transport_module: transport_module,
       transport_state: transport_state,
       window_ms: window_ms,
       max_entries: max_entries,
       changes: nil,
       last_flush: nil,
       timer_ref: nil,
       oldest_change_in_buffer: nil
     }}
  end

  @impl true
  def handle_cast(
        {:publish, changes, source, enqueue_time},
        state
      ) do
    :telemetry.execute(
      Metrics.tracker_changes(),
      %{
        entries: length(changes.joins) + length(changes.leaves)
      },
      %{
        scope: state.scope,
        source: source
      }
    )

    now = System.monotonic_time(:millisecond)
    quiet? = is_nil(state.last_flush) or now - state.last_flush >= state.window_ms

    state = %{
      state
      | changes: CommittedChanges.merge(state.changes, changes),
        oldest_change_in_buffer: state.oldest_change_in_buffer || enqueue_time
    }

    cond do
      is_nil(state.timer_ref) and quiet? -> {:noreply, flush(state)}
      CommittedChanges.size(state.changes) >= state.max_entries -> {:noreply, flush(state)}
      true -> {:noreply, schedule_flush(state)}
    end
  end

  @impl true
  def handle_info({:flush, ref}, %{timer_ref: ref} = state) do
    {:noreply, flush(state)}
  end

  def handle_info({:flush, _stale}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, tracker, reason}, %{tracker: tracker} = state) do
    {:stop, reason, state}
  end

  defp flush(%{changes: changes} = state) do
    longest_wait = System.monotonic_time() - state.oldest_change_in_buffer

    for {partition, {joins, leaves} = diff} <- CommittedChanges.partition_diffs(changes) do
      {duration, _} =
        :timer.tc(
          fn ->
            :ok = state.transport_module.publish(state.transport_state, partition, diff)
          end,
          :native
        )

      :telemetry.execute(
        Metrics.tracker_publish(),
        %{
          duration: duration,
          entries: length(joins) + length(leaves),
          longest_wait: longest_wait
        },
        %{
          scope: state.scope
        }
      )

      tp(
        :rollcall_tracker_published,
        %{
          scope: state.scope,
          partition: partition,
          joins: diff |> elem(0) |> Enum.map(&elem(&1, 0)),
          leaves: diff |> elem(1) |> Enum.map(&elem(&1, 0))
        },
        ignore_side_effects: true
      )
    end

    %{
      state
      | changes: nil,
        last_flush: System.monotonic_time(:millisecond),
        timer_ref: nil,
        oldest_change_in_buffer: nil
    }
  end

  defp schedule_flush(%{timer_ref: nil, window_ms: window_ms, last_flush: last_flush} = state) do
    delay = max(last_flush + window_ms - System.monotonic_time(:millisecond), 0)

    ref = make_ref()
    Process.send_after(self(), {:flush, ref}, delay)

    %{state | timer_ref: ref}
  end

  defp schedule_flush(state), do: state
end
