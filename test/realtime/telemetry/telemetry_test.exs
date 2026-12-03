defmodule Realtime.TelemetryTest do
  use ExUnit.Case, async: true

  alias Realtime.Api.Extensions
  alias Realtime.Api.Tenant
  alias Realtime.Telemetry

  doctest Realtime.Telemetry

  defp tenant(settings), do: %Tenant{external_id: "tenant_id", extensions: [%Extensions{settings: settings}]}

  describe "tenant_region/1" do
    test "is the region of the tenant database" do
      assert Telemetry.tenant_region(tenant(%{"region" => "us-east-1"})) == "us-east-1"
    end

    test "is the same region as Realtime.Tenants.region/1" do
      tenant = tenant(%{"region" => "eu-west-2"})

      assert Telemetry.tenant_region(tenant) == Realtime.Tenants.region(tenant)
    end

    test "is unknown for a tenant that has no region" do
      assert Telemetry.tenant_region(tenant(%{})) == "unknown"
      assert Telemetry.tenant_region(tenant(%{"region" => nil})) == "unknown"
      assert Telemetry.tenant_region(tenant(%{"region" => ""})) == "unknown"
      assert Telemetry.tenant_region(tenant(nil)) == "unknown"
      assert Telemetry.tenant_region(%Tenant{external_id: "tenant_id", extensions: []}) == "unknown"
    end
  end

  describe "tenant_metadata/1" do
    test "takes a tenant" do
      assert Telemetry.tenant_metadata(tenant(%{"region" => "us-east-1"})) ==
               %{tenant: "tenant_id", tenant_region: "us-east-1"}
    end

    test "takes the assigns of a socket" do
      assigns = %{tenant: "tenant_id", tenant_region: "us-east-1", log_level: :error}

      assert Telemetry.tenant_metadata(assigns) == %{tenant: "tenant_id", tenant_region: "us-east-1"}
    end

    test "gives an unknown region for assigns that have no region" do
      assert Telemetry.tenant_metadata(%{tenant: "tenant_id"}) == %{tenant: "tenant_id", tenant_region: "unknown"}
    end
  end

  describe "tenant_metadata/2" do
    test "gives an unknown region for a value that is not a region" do
      assert Telemetry.tenant_metadata("tenant_id", nil) == %{tenant: "tenant_id", tenant_region: "unknown"}
      assert Telemetry.tenant_metadata("tenant_id", "") == %{tenant: "tenant_id", tenant_region: "unknown"}
    end
  end
end
