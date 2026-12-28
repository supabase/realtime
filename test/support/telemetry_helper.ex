defmodule TelemetryHelper do
  @moduledoc """
  Helpers for tests that use `:telemetry_test.attach_event_handlers/2`.
  """

  @doc """
  Like `:telemetry_test.attach_event_handlers/2`, but only for the events that `emitter` emits.

  Telemetry handlers are global, so an async test also receives the events that other tests cause.
  This matters when a test refutes an event that has nothing in its metadata to tell them apart.

  The caller receives the same `{event, ref, measurements, metadata}` messages. The handlers are
  detached when the test exits.
  """
  @spec attach_event_handlers_from(pid(), [[atom()]]) :: reference()
  def attach_event_handlers_from(emitter, events) do
    ref = make_ref()
    config = %{emitter: emitter, receiver: self(), ref: ref}

    :ok = :telemetry.attach_many(ref, events, &__MODULE__.forward_from_emitter/4, config)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(ref) end)

    ref
  end

  @doc false
  # A handler runs in the process that emits the event, so `self()` is the emitter.
  def forward_from_emitter(event, measurements, metadata, config) do
    if self() == config.emitter, do: send(config.receiver, {event, config.ref, measurements, metadata})
  end

  @doc """
  Removes the messages of `event` from the mailbox of the caller, and returns them in the order
  that they arrived, as `{measurements, metadata}`.

  `ref` is the return value of `:telemetry_test.attach_event_handlers/2`. The function does not
  wait. A handler runs in the process that emits the event, so the messages of an event that the
  caller emitted are in the mailbox when the emit returns.
  """
  @spec drain(reference(), [atom()]) :: [{map(), map()}]
  def drain(ref, event) do
    Stream.repeatedly(fn ->
      receive do
        {^event, ^ref, measurements, metadata} -> {measurements, metadata}
      after
        0 -> :done
      end
    end)
    |> Enum.take_while(&(&1 != :done))
  end
end
