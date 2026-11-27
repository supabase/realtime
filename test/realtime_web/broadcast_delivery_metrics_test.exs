defmodule RealtimeWeb.BroadcastDeliveryMetricsTest do
  use ExUnit.Case, async: true

  alias Phoenix.Socket.Broadcast
  alias RealtimeWeb.BroadcastDeliveryMetrics
  alias RealtimeWeb.RealtimeChannel.MessageDispatcher

  setup do
    tenant_id = "tenant-#{System.unique_integer([:positive])}"

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        BroadcastDeliveryMetrics.latency_event(),
        BroadcastDeliveryMetrics.discarded_event()
      ])

    %{tenant_id: tenant_id, ref: ref}
  end

  describe "stamp/2" do
    test "stamps every message at a rate of 1.0" do
      assert {:delivery_stamp, sent_at, origin, :message} = BroadcastDeliveryMetrics.stamp(:message, 1.0)
      assert is_integer(sent_at)
      assert origin == node()
    end

    test "stamps no message at a rate of 0.0" do
      for _ <- 1..100, do: assert(BroadcastDeliveryMetrics.stamp(:message, 0.0) == :message)
    end

    test "stamps about the given fraction of messages" do
      stamped =
        Enum.count(1..10_000, fn _ -> match?({:delivery_stamp, _, _, _}, BroadcastDeliveryMetrics.stamp(:m, 0.1)) end)

      assert stamped in 800..1_200
    end
  end

  describe "record/3" do
    test "records the time since the stamp as local for a message published on this node",
         %{tenant_id: tenant_id, ref: ref} do
      BroadcastDeliveryMetrics.record(tenant_id, System.system_time(:microsecond) - 5_000, node())

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, %{latency: latency},
                      %{tenant: ^tenant_id, origin: :local}}

      assert latency >= 5_000
    end

    test "records a message published on another node as remote", %{tenant_id: tenant_id, ref: ref} do
      BroadcastDeliveryMetrics.record(tenant_id, System.system_time(:microsecond), :"other@127.0.0.2")

      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id, origin: :remote}}
    end

    test "discards a negative latency", %{tenant_id: tenant_id, ref: ref} do
      BroadcastDeliveryMetrics.record(tenant_id, System.system_time(:microsecond) + 60_000_000, :"other@127.0.0.2")

      assert_receive {[:realtime, :broadcast, :delivery, :discarded], ^ref, %{count: 1},
                      %{tenant: ^tenant_id, origin: :remote, reason: :negative}}

      refute_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id}}
    end
  end

  describe "MessageDispatcher.dispatch/3 with a stamped message" do
    setup %{tenant_id: tenant_id} do
      msg = %Broadcast{topic: "realtime:topic", event: "e", payload: %{}}
      %{msg: msg, message: {:tb, tenant_id, BroadcastDeliveryMetrics.stamp(msg, 1.0)}}
    end

    test "sends the unstamped message and records one sample",
         %{tenant_id: tenant_id, ref: ref, msg: msg, message: message} do
      fastlane =
        MessageDispatcher.fastlane_metadata(self(), Phoenix.Socket.V1.JSONSerializer, "realtime:a", :error, tenant_id)

      assert MessageDispatcher.dispatch([{self(), fastlane}, {self(), :not_fastlane}], nil, message) == :ok

      assert_receive {:socket_push, :text, _}
      assert_receive ^msg
      assert_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id, origin: :local}}
      refute_receive {[:realtime, :broadcast, :delivery, :latency], ^ref, _, %{tenant: ^tenant_id}}
      refute_receive {:delivery_stamp, _, _, _}
    end

    test "records nothing when no fastlane socket was sent the message", %{
      tenant_id: tenant_id,
      ref: ref,
      message: message
    } do
      assert MessageDispatcher.dispatch([{self(), :not_fastlane}], nil, message) == :ok

      refute_receive {_, ^ref, _, %{tenant: ^tenant_id}}
    end
  end
end
