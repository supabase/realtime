defmodule RealtimeWeb.RequestMetricsTest do
  use ExUnit.Case, async: true

  alias RealtimeWeb.RequestMetrics

  @event RequestMetrics.event()

  # Handlers attached by :telemetry_test receive every emission in the VM, so each test gets its own
  # tenant and only matches events for it.
  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@event])
    tenant = "request-metrics-#{System.unique_integer([:positive])}"
    {:ok, ref: ref, tenant: tenant}
  end

  # Only a success has no reason of its own, so the reason "none" can never be attached to a failure.
  describe "record/4" do
    test "a success records the reason :none", %{ref: ref, tenant: tenant} do
      RequestMetrics.record(:broadcast, :ws, tenant, :success)

      assert_receive {@event, ^ref, %{count: 1},
                      %{tenant: ^tenant, request: :broadcast, transport: :ws, outcome: :success, reason: :none}}
    end

    test "a failure records the kind and the reason it carries", %{ref: ref, tenant: tenant} do
      RequestMetrics.record(:broadcast, :http, tenant, {:upstream_failure, :query_canceled})

      assert_receive {@event, ^ref, %{count: 1},
                      %{tenant: ^tenant, transport: :http, outcome: :upstream_failure, reason: :query_canceled}}
    end

    test "a success cannot be given a reason", %{ref: ref, tenant: tenant} do
      # apply/3 because the invalid outcome is a type warning on a direct call
      assert_raise FunctionClauseError, fn ->
        apply(RequestMetrics, :record, [:broadcast, :ws, tenant, {:success, :none}])
      end

      refute_receive {@event, ^ref, _, %{tenant: ^tenant}}
    end

    test "records exactly one event per call", %{ref: ref, tenant: tenant} do
      RequestMetrics.record(:broadcast, :ws, tenant, {:rejected, :unauthorized})

      assert_receive {@event, ^ref, _, %{tenant: ^tenant, outcome: :rejected}}
      refute_receive {@event, ^ref, _, %{tenant: ^tenant}}
    end
  end
end
