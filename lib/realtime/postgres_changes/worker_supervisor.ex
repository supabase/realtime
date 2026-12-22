defmodule Realtime.PostgresChanges.WorkerSupervisor do
  @moduledoc """
  A tenant's Postgres Changes v2 tree. Owns the ETS tables its children share so they survive
  either child restarting; either child stopping on purpose stops the tree.
  """
  use Supervisor

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.BatchWorker
  alias Realtime.PostgresChanges.SubscriptionManager
  alias Realtime.PostgresChanges.Subscriptions
  alias Realtime.Tenants.Cache

  def start_link(%{"id" => tenant} = args) do
    name = PostgresChanges.supervisor_id(tenant, args["region"])
    Supervisor.start_link(__MODULE__, args, name: {:via, :syn, name})
  end

  @impl true
  def init(%{"id" => tenant} = args) when is_binary(tenant) do
    Process.set_label({__MODULE__, tenant})
    Logger.metadata(external_id: tenant, project: tenant)
    unless Cache.get_tenant_by_external_id(tenant), do: raise(Realtime.PostgresCdc.Exception)

    args =
      Map.merge(args, %{
        "subscriptions_table" => Subscriptions.new_table(),
        "subscribers_pids_table" => :ets.new(__MODULE__, [:public, :bag])
      })

    children = [
      %{
        id: BatchWorker,
        start: {BatchWorker, :start_link, [args]},
        restart: :transient,
        significant: true
      },
      %{
        id: SubscriptionManager,
        start: {SubscriptionManager, :start_link, [args]},
        restart: :transient,
        significant: true
      }
    ]

    Supervisor.init(children,
      strategy: :one_for_one,
      auto_shutdown: :any_significant,
      max_restarts: 10,
      max_seconds: 60
    )
  end
end
