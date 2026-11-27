defmodule Realtime.PromEx.Plugins.BroadcastDeliveryTest do
  use ExUnit.Case, async: false

  alias Realtime.PromEx.Plugins.BroadcastDelivery
  alias RealtimeWeb.BroadcastDeliveryMetrics

  defmodule MetricsTest do
    use PromEx, otp_app: :realtime_test_broadcast_delivery

    @impl true
    def plugins, do: [BroadcastDelivery]
  end

  @metric "realtime_broadcast_delivery_latency"

  setup_all do
    start_supervised!(MetricsTest)
    :ok
  end

  # The SLO queries this metric by name and le label.
  test "exposes the latency in milliseconds, with the le labels the SLO matches" do
    under = metric_value("#{@metric}_bucket", origin: "local", le: "250.0") || 0
    over = metric_value("#{@metric}_bucket", origin: "local", le: "500.0") || 0

    :telemetry.execute(BroadcastDeliveryMetrics.latency_event(), %{latency: 300_000}, %{tenant: "t", origin: :local})

    assert metric_value("#{@metric}_bucket", origin: "local", le: "250.0") == under
    assert metric_value("#{@metric}_bucket", origin: "local", le: "500.0") == over + 1
  end

  test "counts discarded samples by origin and reason" do
    before = metric_value("realtime_broadcast_delivery_discarded", origin: "remote", reason: "negative") || 0

    :telemetry.execute(BroadcastDeliveryMetrics.discarded_event(), %{count: 1}, %{
      tenant: "t",
      origin: :remote,
      reason: :negative
    })

    assert metric_value("realtime_broadcast_delivery_discarded", origin: "remote", reason: "negative") == before + 1
  end

  defp metric_value(metric, expected_tags) do
    MetricsTest
    |> PromEx.get_metrics()
    |> MetricsHelper.search(metric, expected_tags)
  end
end
