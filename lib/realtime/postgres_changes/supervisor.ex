defmodule Realtime.PostgresChanges.Supervisor do
  @moduledoc "Per-node Postgres Changes v2 processes, and the dynamic supervisors tenant trees run under."
  use Supervisor

  alias Realtime.PostgresChanges

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :syn.add_node_to_scopes(PostgresChanges.scopes())

    children = [
      {PartitionSupervisor, child_spec: Task.Supervisor, name: PostgresChanges.TaskSupervisors},
      PostgresChanges.Validations,
      PostgresChanges.StreamBudget,
      {Registry, keys: :unique, name: PostgresChanges.BatchWorker.Registry},
      {PartitionSupervisor,
       partitions: 20, child_spec: DynamicSupervisor, strategy: :one_for_one, name: PostgresChanges.DynamicSupervisor}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
