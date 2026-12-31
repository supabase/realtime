defmodule Realtime.Tenants.Janitor do
  @moduledoc """
  Scheduled tasks for the Tenants.
  """

  use GenServer
  use Realtime.Logs

  alias Realtime.Tenants.Janitor.MaintenanceTask

  @type t :: %__MODULE__{
          timer: pos_integer() | nil,
          region: String.t() | nil,
          max_children: pos_integer() | nil,
          start_after: pos_integer() | nil,
          randomize: boolean() | nil,
          children_timeout: timeout() | nil,
          sweep_ref: reference() | nil
        }

  defstruct timer: nil,
            region: nil,
            max_children: nil,
            start_after: nil,
            randomize: nil,
            children_timeout: nil,
            sweep_ref: nil

  def start_link(_args) do
    timer = Application.get_env(:realtime, :janitor_schedule_timer)
    start_after = Application.get_env(:realtime, :janitor_run_after_in_ms, 0)
    max_children = Application.get_env(:realtime, :janitor_max_children, 5)
    randomize = Application.get_env(:realtime, :janitor_schedule_randomize)
    children_timeout = Application.get_env(:realtime, :janitor_children_timeout, to_timeout(second: 5))
    region = Realtime.Nodes.region()

    state = %__MODULE__{
      timer: timer,
      region: region,
      max_children: max_children,
      start_after: start_after,
      randomize: randomize,
      children_timeout: children_timeout
    }

    GenServer.start_link(__MODULE__, state, name: __MODULE__)
  end

  @impl true
  def init(%__MODULE__{start_after: start_after} = state) do
    timer = timer(state) + start_after
    Process.send_after(self(), :delete_old_messages, timer)

    Logger.info("Janitor started")
    {:ok, state}
  end

  @table_name Realtime.Tenants.Connect
  @syn_scope Realtime.Tenants.Connect

  @impl true
  def handle_info(:delete_old_messages, state) do
    Logger.info("Janitor started")
    all_tenants = :ets.select(@table_name, [{{:"$1"}, [], [:"$1"]}])

    # Tenants whose Connect process runs on this node
    connected_tenants =
      :syn.registry_select(@syn_scope, [{{:"$1", :"$2", :_}, [{:==, {:node, :"$2"}, {:const, Node.self()}}], [:"$1"]}])

    tenants = Enum.uniq(all_tenants ++ connected_tenants)
    %{max_children: max_children, children_timeout: timeout} = state

    task = Task.Supervisor.async_nolink(Realtime.TaskSupervisor, fn -> sweep(tenants, max_children, timeout) end)

    {:noreply, %{state | sweep_ref: task.ref}}
  end

  # The next sweep is only scheduled here, so two sweeps never compete for the `max_children` of the supervisor
  def handle_info({:DOWN, ref, _, _, _}, %{sweep_ref: ref} = state) do
    Process.send_after(self(), :delete_old_messages, timer(state))
    {:noreply, %{state | sweep_ref: nil}}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  # Ignore in coverage has the tests would require to await a random amount of minutes up to an hour
  # coveralls-ignore-start
  defp timer(%{timer: timer, randomize: true}), do: timer + :timer.minutes(Enum.random(1..59))
  # coveralls-ignore-stop

  defp timer(%{timer: timer}), do: timer

  # Each tenant has its own task, so a tenant whose maintenance crashes or hangs doesn't stop the others
  defp sweep(tenants, max_children, timeout) do
    __MODULE__.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(tenants, &perform_maintenance_task/1,
      max_concurrency: max_children,
      ordered: false,
      timeout: timeout,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.each(fn
      {:ok, _} ->
        :ok

      {:exit, {tenant, _reason}} ->
        log_error("JanitorFailedToDeleteOldMessages", "Scheduled cleanup failed for tenant: #{tenant}",
          external_id: tenant,
          project: tenant
        )
    end)
  end

  defp perform_maintenance_task(tenant_external_id) do
    Logger.metadata(project: tenant_external_id, external_id: tenant_external_id)
    Logger.info("Janitor starting realtime.messages cleanup")
    :ets.delete(@table_name, tenant_external_id)

    with :ok <- MaintenanceTask.run(tenant_external_id) do
      Logger.info("Janitor finished")

      :ok
    end
  end
end
