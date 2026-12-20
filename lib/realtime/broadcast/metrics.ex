defmodule Realtime.Broadcast.Metrics do
  @moduledoc """
  Time from publishing a tenant broadcast to its dispatch to subscriber sockets on a node.

  The time is taken when the message reaches the dispatcher, so it does not depend on how many
  sockets it is sent to. Phoenix.PubSub dispatches once per Registry partition, so a message gets
  one sample per partition that sent it to at least one socket. The stamp is wall clock time, so
  remote samples include the clock difference between nodes; negative ones are discarded.
  """
  @latency_event [:realtime, :broadcast, :delivery, :latency]
  @discarded_event [:realtime, :broadcast, :delivery, :discarded]

  @type stamped(message) :: {:delivery_stamp, sent_at :: integer(), origin :: node(), message}

  @spec latency_event() :: [atom()]
  def latency_event, do: @latency_event

  @spec discarded_event() :: [atom()]
  def discarded_event, do: @discarded_event

  @doc "Stamps `message` if it falls under the sample rate (`BROADCAST_LATENCY_SAMPLE_RATE`)."
  @spec stamp(message, float()) :: stamped(message) | message when message: term()
  def stamp(message, rate \\ sample_rate()) do
    if rate > 0 and :rand.uniform() <= rate,
      do: {:delivery_stamp, System.system_time(:microsecond), node(), message},
      else: message
  end

  defp sample_rate, do: Application.get_env(:realtime, :broadcast_latency_sample_rate, 0.0)

  @spec record(String.t(), integer(), node(), integer()) :: :ok
  def record(tenant_id, sent_at, origin_node, received_at \\ System.system_time(:microsecond)) do
    latency = received_at - sent_at
    metadata = %{tenant: tenant_id, origin: origin(origin_node)}

    if latency < 0 do
      :telemetry.execute(@discarded_event, %{count: 1}, Map.put(metadata, :reason, :negative))
    else
      :telemetry.execute(@latency_event, %{latency: latency}, metadata)
    end
  end

  defp origin(origin_node) when origin_node == node(), do: :local
  defp origin(_origin_node), do: :remote
end
