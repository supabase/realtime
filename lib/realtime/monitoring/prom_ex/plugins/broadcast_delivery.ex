defmodule Realtime.PromEx.Plugins.BroadcastDelivery do
  @moduledoc false
  use PromEx.Plugin

  alias RealtimeWeb.BroadcastDeliveryMetrics

  defmodule Buckets do
    @moduledoc false
    # le labels render as floats: "1.0" ... "1.0e3", "2.5e3", "5.0e3", "1.0e4"
    use Peep.Buckets.Custom,
      buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000]
  end

  @impl true
  def event_metrics(_opts) do
    Event.build(:realtime_broadcast_delivery_metrics, [
      distribution(
        BroadcastDeliveryMetrics.latency_event(),
        event_name: BroadcastDeliveryMetrics.latency_event(),
        measurement: :latency,
        unit: {:microsecond, :millisecond},
        description:
          "Time from publishing a tenant broadcast to its dispatch to subscriber sockets on a node, one sample per PubSub partition that sent it to a socket",
        tags: [:origin],
        reporter_options: [peep_bucket_calculator: Buckets]
      ),
      counter(
        BroadcastDeliveryMetrics.discarded_event(),
        event_name: BroadcastDeliveryMetrics.discarded_event(),
        description: "Broadcast delivery latency samples discarded as negative (clock difference)",
        tags: [:origin, :reason]
      )
    ])
  end
end
