defmodule Rollcall.TelemetryTimingTransportTest do
  # These tests use the mock transport, so the module cannot run at the same time as other modules.
  # See `Rollcall.MockTransportHelpers`. The other timing tests are in `Rollcall.TelemetryTimingTest`.
  use Rollcall.Case, async: false

  import Mox, only: [stub: 3]
  import Rollcall.MockTransportHelpers, only: [mock_transport: 1]
  import Rollcall.NetworkHelpers, only: [tick: 1]
  import Rollcall.TrackerHelpers, only: [remote_pid: 2]
  import Rollcall.Tracker.Messages, only: [snapshot: 3, stamp: 2, wire_entry: 4]

  @send Rollcall.Metrics.tracker_heartbeat_send()
  @apply_event Rollcall.Metrics.tracker_heartbeat_apply()
  @publish Rollcall.Metrics.tracker_publish()

  @node_a :a@host

  setup :mock_transport

  setup %{scope: scope} do
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(id, [@send, @apply_event, @publish], &__MODULE__.handle_event/4, %{
      pid: self(),
      scope: scope
    })

    on_exit(fn -> :telemetry.detach(id) end)
  end

  def handle_event(event, measurements, %{scope: scope} = metadata, %{pid: pid, scope: scope}) do
    send(pid, {:telemetry, event, measurements, metadata})
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  test "heartbeat send measures the call to the transport", %{scope: scope, rollcall: rollcall} do
    tracker = start_tracker_with(rollcall, scope, slow_transport(broadcast_ms: 30))

    tick(tracker)

    assert_receive {:telemetry, @send, %{duration: duration}, %{scope: ^scope}}
    assert ms(duration) >= 30
  end

  test "heartbeat apply does not include the publish", %{scope: scope, rollcall: rollcall} do
    tracker = start_tracker_with(rollcall, scope, slow_transport(publish_ms: 200))

    deliver(tracker, scope, snapshot(remote_pid(@node_a, 1), stamp(1, 1), [wire_entry("partition", "a", "key", %{})]))

    assert_receive {:telemetry, @apply_event, %{duration: apply_duration}, %{scope: ^scope}}
    # The publisher ends the publish after `deliver/3` returns.
    assert_receive {:telemetry, @publish, %{duration: publish_duration}, %{scope: ^scope}}, 1_000
    assert ms(apply_duration) < 200
    assert ms(publish_duration) >= 200
  end

  # The mock transport, with a wait in `broadcast/2` and in `publish/3`, so a test can tell which of
  # them an event measures.
  defp slow_transport(opts) do
    broadcast_ms = Keyword.get(opts, :broadcast_ms, 0)
    publish_ms = Keyword.get(opts, :publish_ms, 0)

    stub(Rollcall.MockTransport, :broadcast, fn _state, _message ->
      Process.sleep(broadcast_ms)
      :ok
    end)

    stub(Rollcall.MockTransport, :publish, fn _state, _partition, _diff ->
      Process.sleep(publish_ms)
      :ok
    end)

    {Rollcall.MockTransport, []}
  end

  defp start_tracker_with(rollcall, scope, transport) do
    start_supervised!(
      {Rollcall.Tracker, {scope, name: rollcall, heartbeat_period_in_ms: :manual, transport: transport}}
    )
  end

  defp deliver(tracker, scope, message) do
    send(tracker, {:deliver, scope, message})
    :sys.get_state(tracker)
    :ok
  end

  defp ms(native), do: System.convert_time_unit(native, :native, :millisecond)
end
