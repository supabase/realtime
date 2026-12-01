defmodule Rollcall.Tracker.Publisher do
  @moduledoc """
  Provides a GenServer that handles publishing of diffs to local subscribers.
  """

  use GenServer

  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  @impl true
  def init(%{scope: scope, tracker: tracker, transport_module: transport_module, transport_state: transport_state}) do
    Process.set_label({:rollcall_publisher, scope})

    Process.monitor(tracker)

    {:ok,
     %{
       tracker: tracker,
       transport_module: transport_module,
       transport_state: transport_state
     }}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, tracker, reason}, %{tracker: tracker} = state) do
    {:stop, reason, state}
  end
end
