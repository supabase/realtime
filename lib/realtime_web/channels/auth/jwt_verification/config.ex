defmodule RealtimeWeb.JwtVerification.Config do
  @moduledoc """
  Runtime configuration of `RealtimeWeb.JwtVerification`.

  Values are read on every call rather than compiled in, so `Application.put_env/3` on a running
  node takes effect right away.
  """

  @doc """
  Algorithms currently accepted, from the `:jwt_accepted_algorithms` config.
  """
  @spec accepted_algorithms() :: [binary()]
  def accepted_algorithms, do: Application.fetch_env!(:realtime, :jwt_accepted_algorithms)
end
