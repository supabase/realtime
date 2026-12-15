defmodule RealtimeWeb.RealtimeChannel.BroadcastErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed broadcast.

  The catalog gives each error its code, message and `kind`. This module holds only what is different for a
  broadcast: how it logs each error, and the atom that the client receives in the ack.

  The ack is the underscored log code, for example `UnableToConnectToProject` gives
  `:unable_to_connect_to_project`. An error that this module does not list acks `:unable_to_handle_broadcast`
  and logs under `UnableToHandleBroadcast`, even when the catalog lists it for another path.

  A broadcast logs the errors that the database connection lookup returns with the reason of the error after the code,
  for example `DatabaseLackOfConnections: :tenant_db_too_many_connections`. `tenant_database_unavailable` logs
  its catalog message, as the write authorization does.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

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

  # The reasons with their own ack and log line. Any other reason is unhandled.
  @own_reasons @connect_reasons ++
                 @silent_reasons ++
                 [
                   :rls_policy_error,
                   :query_canceled,
                   :increase_connection_pool,
                   :missing_partition,
                   :unable_to_set_policies,
                   :tenant_database_unavailable,
                   :tenant_suspended,
                   :persistence_invalid_ttl,
                   :unsupported_payload,
                   :broadcast_backlog
                 ]

  @doc """
  Returns the `ClientError` to log for a broadcast error, or `nil` when the broadcast does not log it.
  """
  @spec log_as(ClientError.t()) :: ClientError.t() | nil
  def log_as(%ClientError{reason: reason}) when reason in @silent_reasons, do: nil

  def log_as(%ClientError{reason: reason} = client_error) when reason in @connect_reasons do
    %{client_error | log_message: detail(client_error)}
  end

  def log_as(%ClientError{reason: reason} = client_error) when reason in @own_reasons, do: client_error

  def log_as(%ClientError{} = client_error) do
    %{client_error | code: "UnableToHandleBroadcast", log_message: detail(client_error)}
  end

  @doc """
  Returns the atom for the ack of a broadcast error, or `nil` when the channel closes instead of acking.
  """
  @spec ack(ClientError.t()) :: atom() | nil
  def ack(%ClientError{reason: :broadcast_backlog}), do: nil
  def ack(%ClientError{reason: :unsupported_payload}), do: :persistence_failed

  def ack(%ClientError{reason: reason, code: code}) when reason in @own_reasons,
    do: code |> Macro.underscore() |> String.to_atom()

  def ack(%ClientError{}), do: :unable_to_handle_broadcast

  @doc """
  Returns the response to a broadcast error. `{:shutdown, message}` stops the channel. `{:reply, reply}` is the ack
  of a channel that acknowledges broadcasts.
  """
  @spec response(ClientError.t()) :: {:shutdown, String.t()} | {:reply, {:error, %{error: atom()}}}
  def response(%ClientError{reason: :broadcast_backlog, message: message}), do: {:shutdown, message}
  def response(%ClientError{} = client_error), do: {:reply, reply(client_error)}

  @doc """
  Returns the ack reply of a broadcast error: the `ack` in the error key. It is not defined for the channel stop,
  which has no ack.
  """
  @spec reply(ClientError.t()) :: {:error, %{error: atom()}}
  def reply(%ClientError{} = client_error), do: {:error, %{error: ack(client_error)}}

  @doc """
  Returns the outcome that the request metrics record for a broadcast error: its `kind` and the reason.
  The reason is the ack. The channel stop has no ack, so its reason is the reason of the error.
  """
  @spec outcome(ClientError.t()) :: {ClientError.kind(), atom()}
  def outcome(%ClientError{kind: kind, reason: :broadcast_backlog}), do: {kind, :broadcast_backlog}
  def outcome(%ClientError{kind: kind} = client_error), do: {kind, ack(client_error)}

  # The last element of an error tuple: the reason that the handler returned with it.
  defp detail(%ClientError{error: error}) when is_tuple(error), do: elem(error, tuple_size(error) - 1)
  defp detail(%ClientError{error: error}), do: error
end
