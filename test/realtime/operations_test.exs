defmodule Realtime.OperationsTest do
  # A peer node and a global stub
  use Realtime.DataCase, async: false
  use Mimic

  import ExUnit.CaptureIO

  alias Realtime.Operations
  alias Realtime.PostgresChanges

  setup :set_mimic_global

  describe "rebalance/0" do
    test "stops a Postgres Changes v2 tree that runs away from its region" do
      {:ok, _node} = Clustered.start(nil, extra_config: [{:realtime, :region, "ap-southeast-2"}])
      %{tenant: tenant} = Integrations.checkout_tenant_connect_and_setup_postgres_changes()
      tenant_id = tenant.external_id

      {:ok, sup} = PostgresChanges.start(%{"id" => tenant_id, "region" => "ap-southeast-2"})
      ref = Process.monitor(sup)

      # rebalance/0 lists the tenants with users from the :users scope of :syn, which nothing
      # registers in any more: users are counted in Forum.Census.
      stub(:syn, :group_names, fn :users -> [tenant_id] end)

      capture_io(fn -> assert Operations.rebalance() == 1 end)

      assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}
    end
  end
end
