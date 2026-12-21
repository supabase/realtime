defmodule RealtimeWeb.RealtimeChannel.PresenceErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed presence message.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a presence message: how it logs each error, and the response for each error.

  Presence logs most errors under the `UnableToHandlePresence` code, with the error's own code and message
  after it, for example `UnableToHandlePresence: RlsPolicyError: permission denied`. The errors that only
  presence returns keep their own codes, so each documented presence code still appears in the logs: the
  rate limit, a track payload that is not a map, a failed track and an unknown event.

  The response is one of three shapes:

    * a system push that closes the channel, for the rate limit and a track payload that is too large.
    * `%{reason: message}`, for a track payload that is not a map.
    * an empty response, for every other error.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @own_code_reasons [
    :presence_rate_limit_exceeded,
    :invalid_presence_payload,
    :unable_to_track_presence,
    :unknown_presence_event
  ]

  @doc """
  Returns the `ClientError` to log for a presence error, or `nil` when presence does not log it.
  """
  @spec log_as(ClientError.t()) :: ClientError.t() | nil
  # The shutdown logs ChannelShutdown with the message
  def log_as(%ClientError{reason: :payload_size_exceeded}), do: nil
  def log_as(%ClientError{reason: reason} = client_error) when reason in @own_code_reasons, do: client_error

  def log_as(%ClientError{code: code} = client_error) do
    %{
      client_error
      | code: "UnableToHandlePresence",
        log_message: "#{code}: #{ClientError.log_text(client_error)}",
        level: :error,
        throttle: nil
    }
  end

  @spec response(ClientError.t()) :: {:shutdown, String.t()} | {:reply, :error | {:error, %{reason: String.t()}}}
  def response(%ClientError{reason: :presence_rate_limit_exceeded, message: message}), do: {:shutdown, message}
  def response(%ClientError{reason: :payload_size_exceeded}), do: {:shutdown, "Track message size exceeded"}

  def response(%ClientError{reason: :invalid_presence_payload, message: message}),
    do: {:reply, {:error, %{reason: message}}}

  def response(%ClientError{}), do: {:reply, :error}
end
