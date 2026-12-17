defmodule RealtimeWeb.BroadcastHttpErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed broadcast over the HTTP API.

  The catalog gives each error its code, message and `kind`. This module holds only what is different for an HTTP
  broadcast: the status and the message of the reply, and how it logs each error.

  An error of validation replies with the errors of its changeset. The other errors reply with a status and a
  message. `RealtimeWeb.FallbackController` sends the reply.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  # The reasons of an error of validation. The reply sends the errors of the changeset.
  @changeset_reasons [:payload_size_exceeded, :invalid_request]

  # The reasons that log the catalog's log line
  @logged_reasons [
    :rls_policy_error,
    :query_canceled,
    :tenant_database_unavailable,
    :tenant_db_too_many_connections,
    :missing_partition,
    :unable_to_set_policies
  ]

  @doc """
  Returns the reply to a broadcast error: `{:changeset, changeset}` for an error of validation, or the status and
  the message.
  """
  @spec response(ClientError.t()) :: {:changeset, Ecto.Changeset.t()} | {atom(), String.t()}
  def response(%ClientError{reason: reason, error: {:error, changeset}}) when reason in @changeset_reasons,
    do: {:changeset, changeset}

  def response(%ClientError{reason: :tenant_suspended}), do: {:forbidden, "Tenant is suspended"}
  def response(%ClientError{reason: :private_only, message: message}), do: {:forbidden, message}
  def response(%ClientError{reason: :unauthorized}), do: {:forbidden, "Unauthorized"}

  def response(%ClientError{reason: reason, message: message}) when reason in [:rate_limit_exceeded, :batch_too_large],
    do: {:too_many_requests, message}

  def response(%ClientError{reason: :increase_connection_pool}), do: {:too_many_requests, "Connection pool exhausted"}
  def response(%ClientError{reason: :persistence_invalid_ttl, message: message}), do: {:unprocessable_entity, message}
  def response(%ClientError{reason: :rls_policy_error}), do: {:unprocessable_entity, "RLS policy error"}
  def response(%ClientError{reason: :query_canceled}), do: {:unprocessable_entity, "Query canceled"}
  def response(%ClientError{reason: :missing_partition}), do: {:unprocessable_entity, "Missing messages partition"}

  def response(%ClientError{reason: :tenant_database_unavailable}),
    do: {:unprocessable_entity, "Tenant database unavailable"}

  def response(%ClientError{reason: :initializing}), do: {:unprocessable_entity, "Tenant database initializing"}

  def response(%ClientError{reason: :tenant_db_too_many_connections}),
    do: {:unprocessable_entity, "Tenant database has too many connections"}

  def response(%ClientError{reason: :connect_rate_limit_reached}),
    do: {:unprocessable_entity, "Connect rate limit reached"}

  def response(%ClientError{reason: reason}) when reason in [:rpc_timeout, :rpc_error],
    do: {:internal_server_error, "RPC error"}

  def response(%ClientError{reason: :unable_to_set_policies}),
    do: {:internal_server_error, "Unable to authorize broadcast"}

  def response(%ClientError{}), do: {:internal_server_error, "Unable to handle broadcast"}

  @doc """
  Returns the `ClientError` to log for a broadcast error, or `nil` when the broadcast does not log it.
  """
  @spec log_as(ClientError.t()) :: ClientError.t() | nil
  def log_as(%ClientError{reason: reason} = client_error) when reason in @logged_reasons, do: client_error

  def log_as(%ClientError{reason: reason} = client_error) when reason in [:rpc_timeout, :rpc_error],
    do: %{client_error | code: "RpcError", log_message: detail(client_error)}

  def log_as(%ClientError{}), do: nil

  # The last element of an error tuple: the reason that the handler returned with it.
  defp detail(%ClientError{error: error}) when is_tuple(error), do: elem(error, tuple_size(error) - 1)
end
