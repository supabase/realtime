defmodule RealtimeWeb.RealtimeChannel.BroadcastErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed broadcast.

  The catalog gives each error its code, message and `kind`. This module holds only what is different for a
  broadcast: how it logs each error, and the atom that the client receives in the ack.

  The ack is the underscored log code, for example `UnableToConnectToProject` gives
  `:unable_to_connect_to_project`. The errors that Realtime cannot name to the client ack
  `:unable_to_handle_broadcast`.

  A broadcast logs the errors that the database connection lookup returns with the reason of the error after the code,
  for example `DatabaseLackOfConnections: :tenant_db_too_many_connections`.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  # The reasons that the client sees as :unable_to_handle_broadcast, and that log under that code.
  @unhandled_reasons [:rpc_error, :rpc_timeout, :unknown, :exception]

  # The reasons that the database connection lookup returns, which log the reason of the error as the text.
  @connect_reasons [:tenant_db_too_many_connections, :connect_rate_limit_reached, :initializing]

  # No log line comes from the broadcast for these. Realtime.Messages logs a failed persistence, and
  # a rate limited persistence logs one aggregate line.
  @silent_reasons [
    :unauthorized,
    :payload_size_exceeded,
    :persistence_rate_limit,
    :persistence_buffer_full,
    :persistence_unauthorized,
    :persistence_failed,
    :persistence_unavailable,
    :persistence_timeout
  ]

  @doc """
  Returns the `ClientError` to log for a broadcast error, or `nil` when the broadcast does not log it.
  """
  @spec log_as(ClientError.t()) :: ClientError.t() | nil
  def log_as(%ClientError{reason: reason}) when reason in @silent_reasons, do: nil

  def log_as(%ClientError{reason: reason} = client_error) when reason in @unhandled_reasons do
    %{client_error | code: "UnableToHandleBroadcast", log_message: detail(client_error)}
  end

  def log_as(%ClientError{reason: reason} = client_error) when reason in @connect_reasons do
    %{client_error | log_message: detail(client_error)}
  end

  def log_as(%ClientError{} = client_error), do: client_error

  @doc """
  Returns the atom for the ack of a broadcast error, or `nil` when the channel closes instead of acking.
  """
  @spec ack(ClientError.t()) :: atom() | nil
  def ack(%ClientError{reason: :broadcast_backlog}), do: nil
  def ack(%ClientError{reason: :unsupported_payload}), do: :persistence_failed
  def ack(%ClientError{reason: reason}) when reason in @unhandled_reasons, do: :unable_to_handle_broadcast
  def ack(%ClientError{code: code}), do: code |> Macro.underscore() |> String.to_atom()

  # The last element of the error: the reason that the handler returned with it.
  defp detail(%ClientError{error: error}), do: elem(error, tuple_size(error) - 1)
end
