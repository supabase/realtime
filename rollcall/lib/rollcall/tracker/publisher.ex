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
          transport_state: term()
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
    GenServer.cast(server, {:publish, changes, source})
  end

  @impl true
  def init(%{scope: scope, tracker: tracker, transport_module: transport_module, transport_state: transport_state}) do
    Process.set_label({:rollcall_publisher, scope})

    Process.monitor(tracker)

    {:ok,
     %{
       scope: scope,
       tracker: tracker,
       transport_module: transport_module,
       transport_state: transport_state
     }}
  end

  @impl true
  def handle_cast({:publish, changes, source}, state) do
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
          entries: length(joins) + length(leaves)
        },
        %{
          scope: state.scope,
          source: source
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

    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, tracker, reason}, %{tracker: tracker} = state) do
    {:stop, reason, state}
  end
end
