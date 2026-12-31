defmodule Realtime.PostgresChanges.SupervisorTest do
  use Realtime.DataCase, async: true

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.BatchWorker
  alias Realtime.PostgresChanges.SubscriptionManager

  describe "PostgresChanges.Supervisor" do
    test "runs what Postgres Changes v2 needs on every node" do
      children =
        PostgresChanges.Supervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {id, pid, _type, _modules} -> {id, is_pid(pid)} end)
        |> Enum.sort()

      assert children ==
               Enum.sort([
                 {PostgresChanges.TaskSupervisors, true},
                 {PostgresChanges.Validations, true},
                 {PostgresChanges.StreamBudget, true},
                 {PostgresChanges.BatchWorker.Registry, true},
                 {PostgresChanges.DynamicSupervisor, true}
               ])

      assert PostgresChanges.scopes() -- :syn.node_scopes() == []
    end
  end

  describe "PostgresChanges.WorkerSupervisor" do
    setup do: Integrations.checkout_tenant_connect_and_setup_postgres_changes()

    test "runs the worker and the subscription manager once, and stops when either stops on purpose", %{
      tenant: tenant
    } do
      {:ok, sup} = PostgresChanges.start(%{"id" => tenant.external_id, "region" => "us-east-1"})
      ref = Process.monitor(sup)

      assert {^sup, %{region: "us-east-1"}} = :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id)
      assert {:error, {:already_started, ^sup}} = PostgresChanges.start(%{"id" => tenant.external_id})

      children = Map.new(Supervisor.which_children(sup), fn {id, pid, _, _} -> {id, pid} end)
      assert %{BatchWorker => poller, SubscriptionManager => manager} = children
      assert [{^poller, nil}] = Registry.lookup(BatchWorker.Registry, tenant.external_id)

      :sys.get_state(manager)
      GenServer.stop(manager, {:shutdown, :test})

      assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 5_000
    end

    test "a crashed child is started again", %{tenant: tenant} do
      {:ok, sup} = PostgresChanges.start(%{"id" => tenant.external_id, "region" => "us-east-1"})
      [{poller, nil}] = Registry.lookup(BatchWorker.Registry, tenant.external_id)

      Process.exit(poller, :kill)

      assert_eventually match?(
                          [{pid, nil}] when pid != poller,
                          Registry.lookup(BatchWorker.Registry, tenant.external_id)
                        )

      assert Process.alive?(sup)
    end
  end
end
