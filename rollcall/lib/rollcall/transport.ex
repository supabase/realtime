defmodule Rollcall.Transport do
  @moduledoc """
  Defines the interface a `Rollcall.Tracker` uses to send and receive messages,
  and to publish the diffs of its view.

  This behaviour abstracts away the underlying transport and structure of the messages
  so `Rollcall.Tracker`s can work independently of the messaging and network environment.

  The tracker holds no subscribers. The transport delivers the diffs to them.
  The transport also tells the tracker whether the node still needs it. See
  `active?/1`.

  """
  alias Rollcall.Tracker.Messages

  @type heartbeat_message :: Messages.snapshot() | Messages.diff() | Messages.request()

  @doc """
  init is called when a tracker starts.

  Implementations should perform any setup that's needed and return the value that will
  be passed into subsequent transport calls.
  """
  @callback init(scope :: Rollcall.scope(), opts :: Keyword.t()) :: {:ok, t :: any}
  @doc """
  Called to send a heartbeat message.
  """
  @callback heartbeat(t :: any, message :: heartbeat_message()) :: :ok

  @doc """
  Called to publish a diff of a partition to the subscribers of that partition
  on this node.

  The publisher of the tracker calls this function in its own process. See
  "Publisher" in `Rollcall.Tracker`. The tracker writes the change to the view
  before the publisher calls the function. A subscriber that reads the state
  after it receives a diff finds the change in the state, or a later change.

  The publisher calls the function once for each partition that has a change.
  It never passes an empty diff. It calls the function in the order of the
  changes, so the diffs of one key arrive in order.

  The tracker does not wait for the function. A slow function delays the diffs
  that follow it, and it does not delay the calls or the heartbeats of the
  tracker.

  The function returns `:ok`. Any other return stops the publisher and the
  tracker.
  """
  @callback publish(t :: any, partition :: Rollcall.partition(), diff :: Rollcall.partition_diff()) :: :ok

  @doc """
  Called to send one message to the tracker of the same scope on `node`. Use
  `heartbeat/2` to send to all peers.
  """
  @callback send_to(t :: any(), node :: node(), message :: Messages.t()) :: :ok

  @doc """
  Called when a message is received by the tracker.

  The raw message will be passed in, this is the message in the same structure the transport
  sent it. Implementations should "unwrap" that message and return a valid `Rollcall.Tracker.Messages`
  structure.

  If the message is unknown or shouldn't be processed by the tracker, implementations can return `:ignore`.
  """
  @callback unwrap(t :: any, raw :: any) :: {:ok, scope :: Rollcall.scope(), message :: Messages.t()} | :ignore

  @doc """
  Called when the grace period of a tracker with no entry ends. Returns `true`
  when the node still needs the tracker, and `false` otherwise.

  The tracker stops when the function returns `false`. It starts the grace
  period again when the function returns `true`.

  Return `true` while a process on this node reads the scope. 

  The tracker calls this function in its own process, once for each grace
  period. The tracker waits for the function, so keep it fast.

  The callback is optional. A transport that does not implement it is not
  active.
  """
  @callback active?(t :: any) :: boolean()

  @optional_callbacks active?: 1
end
