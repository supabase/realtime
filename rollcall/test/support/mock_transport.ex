defmodule Rollcall.MockTransportHelpers do
  @moduledoc """
  Sets up `Rollcall.MockTransport` for a test.

  Add `setup :mock_transport` to a test module. The module must use
  `async: false`, because the setup uses the global mode of Mox. The tracker
  and the publisher call the transport in their own processes, and the global
  mode lets them use the stubs of the test.

  The mock behaves like `Rollcall.Transport.PassThrough`, and it is not active.
  A test changes one callback with `Mox.stub/3` or `Mox.expect/4`. Use
  `{Rollcall.MockTransport, []}` as the `:transport` option.
  """

  import Mox

  @doc "The setup callback. Stubs each callback of the mock like `PassThrough`."
  @spec mock_transport(map()) :: :ok
  def mock_transport(context) do
    set_mox_global(context)
    stub_mock(context)
  end

  @doc """
  The setup callback for a test module that uses `async: true`. It uses the
  private mode of Mox, so the stubs belong to the test process. A process that
  calls the mock needs `Mox.allow/3` from the test, before the first call.

  Use it only when the test starts the process that calls the transport, and
  the process does not call the transport while it starts. A tracker calls
  `init/2` of the transport when it starts, so a test of a tracker uses
  `mock_transport/1`.
  """
  @spec private_mock_transport(map()) :: :ok
  def private_mock_transport(context) do
    set_mox_private(context)
    stub_mock(context)
  end

  defp stub_mock(context) do
    verify_on_exit!(context)

    stub_with(Rollcall.MockTransport, Rollcall.Transport.PassThrough)
    set_active(false)
  end

  @doc """
  Makes the next call of `init/2` of the mock raise "transport init failed".
  The later calls behave like `PassThrough`.

  An `expect` replaces a stub that exists for the same function. The function
  therefore sets the stub again after it sets the expectation.
  """
  @spec fail_next_init() :: :ok
  def fail_next_init do
    expect(Rollcall.MockTransport, :init, fn _scope, _opts -> raise "transport init failed" end)
    stub(Rollcall.MockTransport, :init, &Rollcall.Transport.PassThrough.init/2)
    :ok
  end

  @doc """
  Stubs `publish/3` of the mock. The stub runs in the process of the publisher.

  Options:

    * `:to` - the pid that gets `{:published, partition, diff}` for each publish.
      The default is no pid, and the stub sends nothing.
    * `:delay_ms` - the time that the stub waits before it sends the message.
      The default is 0.
    * `:result` - the value that the stub returns. The default is `:ok`.
  """
  @spec script_publish(keyword()) :: :ok
  def script_publish(opts \\ []) do
    to = Keyword.get(opts, :to)
    delay_ms = Keyword.get(opts, :delay_ms, 0)
    result = Keyword.get(opts, :result, :ok)

    stub(Rollcall.MockTransport, :publish, fn _scope, partition, diff ->
      Process.sleep(delay_ms)
      if to, do: send(to, {:published, partition, diff})
      result
    end)

    :ok
  end

  @doc """
  Stubs `publish/3` of the mock. The stub reads the partition with
  `Rollcall.state/3` in the process of the publisher, and sends
  `{:published, partition, diff, state}` to the test process. `state` is what
  the view held when the publisher called `publish/3`.
  """
  @spec probe_publishes(atom()) :: :ok
  def probe_publishes(rollcall) do
    test = self()

    stub(Rollcall.MockTransport, :publish, fn scope, partition, diff ->
      send(test, {:published, partition, diff, Rollcall.state(rollcall, scope, partition)})
      :ok
    end)

    :ok
  end

  @doc "Sets the value that `active?/1` of the mock returns from now on."
  @spec set_active(boolean()) :: :ok
  def set_active(value) do
    stub(Rollcall.MockTransport, :active?, fn _state -> value end)
    :ok
  end
end
