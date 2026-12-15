defmodule RealtimeWeb.RealtimeChannel.ReplayHoldSender do
  @moduledoc """
  `Phoenix.PubSub.Sender` for a channel that joins with replay, while it reads the replay.

  The channel subscribes with it before the replay is read, so a message sent meanwhile is either replayed or
  delivered live. It sends each message to the channel process, which delivers it after the replay with its
  `RealtimeWeb.RealtimeChannel.FastlaneSender`.
  """

  @behaviour Phoenix.PubSub.Sender

  @spec sender() :: {module(), :hold}
  def sender, do: {__MODULE__, :hold}

  @impl Phoenix.PubSub.Sender
  def send(pid, :hold, message, state) do
    Kernel.send(pid, {:held_message, message})
    state
  end
end
