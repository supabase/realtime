defmodule Realtime.Broadcast.MetricsTest do
  use ExUnit.Case, async: true

  alias Realtime.Broadcast.Metrics

  setup do
    tenant_id = "tenant-#{System.unique_integer([:positive])}"

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        Metrics.latency_event(),
        Metrics.discarded_event()
      ])

    %{tenant_id: tenant_id, ref: ref}
  end

  describe "stamp/2" do
    test "stamps every message at a rate of 1.0" do
      assert {:delivery_stamp, sent_at, origin, :message} = Metrics.stamp(:message, 1.0)
      assert is_integer(sent_at)
      assert origin == node()
    end

    test "stamps no message at a rate of 0.0" do
      for _ <- 1..100, do: assert(Metrics.stamp(:message, 0.0) == :message)
    end
  end

  describe "record/4" do
    test "records the time since the stamp as local for a message published on this node",
         %{tenant_id: tenant_id, ref: ref} do
      Metrics.record(tenant_id, System.system_time(:microsecond) - 5_000, node())

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, %{latency: latency},
                      %{tenant: ^tenant_id, origin: :local}}

      assert latency >= 5_000
    end

    test "records the time between the stamp and the given receive time", %{tenant_id: tenant_id, ref: ref} do
      Metrics.record(tenant_id, 1_000, node(), 3_500)

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, %{latency: 2_500}, %{tenant: ^tenant_id}}
    end

    test "records a message published on another node as remote", %{tenant_id: tenant_id, ref: ref} do
      Metrics.record(tenant_id, System.system_time(:microsecond), :"other@127.0.0.2")

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id, origin: :remote}}
    end

    test "discards a negative latency", %{tenant_id: tenant_id, ref: ref} do
      Metrics.record(tenant_id, System.system_time(:microsecond) + 60_000_000, :"other@127.0.0.2")

      assert_receive {[:realtime, :broadcast, :delivery, :discarded], ^ref, %{count: 1},
                      %{tenant: ^tenant_id, origin: :remote, reason: :negative}}

      refute_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id}}
    end
  end
end
