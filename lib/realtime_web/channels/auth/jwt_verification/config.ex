defmodule RealtimeWeb.JwtVerification.Config do
  @moduledoc """
  Runtime configuration of `RealtimeWeb.JwtVerification`.

  Values are read on every call rather than compiled in, so `Application.put_env/3` on a running
  node takes effect right away.
  """

  @doc """
  Algorithms currently turned off, from the `:jwt_denied_algorithms` config.

  `RealtimeWeb.JwtVerification.supported_algorithms/0` lists the names to pick from.
  """
  @spec denied_algorithms() :: [binary()]
  def denied_algorithms, do: Application.fetch_env!(:realtime, :jwt_denied_algorithms)
end
