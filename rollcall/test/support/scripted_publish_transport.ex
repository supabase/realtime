defmodule Rollcall.Transport.ScriptedPublish do
  @moduledoc """
  A transport for tests that control `publish/3`.

  The options of `init/2`:

    * `:to` - the pid that receives `{:published, partition, diff}` for each
      publish. The default is no pid, and the transport sends nothing.
    * `:delay_ms` - the time that `publish/3` waits before it reports the diff.
      The default is 0.
    * `:result` - the value that `publish/3` returns. The default is `:ok`.

  The transport unwraps a message like `Rollcall.Transport.PassThrough`, and it
  sends no heartbeat.
  """

  @behaviour Rollcall.Transport

  alias Rollcall.Transport.PassThrough

  @impl true
  def init(_scope, opts) do
    {:ok,
     %{
       to: Keyword.get(opts, :to),
       delay_ms: Keyword.get(opts, :delay_ms, 0),
       result: Keyword.get(opts, :result, :ok)
     }}
  end

  @impl true
  def broadcast(_state, _message), do: :ok

  @impl true
  def send_to(_state, _node, _message), do: :ok

  @impl true
  def publish(%{to: to, delay_ms: delay_ms, result: result}, partition, diff) do
    Process.sleep(delay_ms)
    if to, do: send(to, {:published, partition, diff})
    result
  end

  @impl true
  defdelegate unwrap(state, raw), to: PassThrough
end
