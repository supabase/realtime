defmodule Realtime.PostgresCdcTest do
  use Realtime.DataCase, async: true

  import ExUnit.CaptureLog

  alias Realtime.Api.Tenant
  alias Realtime.PostgresCdc
  alias Realtime.PostgresChanges

  @pgoutput_flag "postgres_changes_pgoutput"

  describe "driver/1" do
    test "a postgres_cdc_default with no driver is an error, whatever the flag" do
      %Tenant{} = tenant = PostgresChangesHelpers.set_flag(@pgoutput_flag, tenant_fixture().external_id, true)

      assert {:error, "No driver found for key unknown"} =
               PostgresCdc.driver(%{tenant | postgres_cdc_default: "unknown"})
    end
  end

  describe "stop_all/2" do
    test "stops Postgres Changes v2 too" do
      %{tenant: tenant} = Integrations.checkout_tenant_connect_and_setup_postgres_changes()

      assert PostgresChanges in PostgresCdc.available_drivers()

      {:ok, pid} = PostgresChanges.start(%{"id" => tenant.external_id, "region" => "us-east-1"})
      ref = Process.monitor(pid)

      capture_log(fn -> assert :ok = PostgresCdc.stop_all(tenant) end)

      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
    end
  end
end
