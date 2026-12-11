defmodule RealtimeWeb.RealtimeChannel.JoinErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed join.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a join: the error that also closes the socket, the error it does not log, and the replies that leave out
  the code.

  The join reply is `%{reason: "Code: message"}`. SDKs read the code before the first ":".
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  # These replies have no code
  @uncoded_replies [:unable_to_set_policies, :unknown, :exception]

  @spec disconnect?(ClientError.t()) :: boolean()
  # The tenant no longer exists, so the socket closes too
  def disconnect?(%ClientError{reason: :tenant_not_found}), do: true
  def disconnect?(%ClientError{}), do: false

  @spec log?(ClientError.t()) :: boolean()
  # RealtimeWeb.RealtimeChannel.limit_channels/2 logs the limit once, when a join takes the last channel slot.
  # A refused join does not log, so a client that keeps retrying does not flood the logs.
  def log?(%ClientError{reason: :too_many_channels}), do: false
  def log?(%ClientError{}), do: true

  @spec reply(ClientError.t()) :: {:error, %{reason: String.t()}}
  def reply(%ClientError{reason: reason, message: message}) when reason in @uncoded_replies,
    do: {:error, %{reason: message}}

  def reply(%ClientError{code: code, message: message}), do: {:error, %{reason: "#{code}: #{message}"}}
end
