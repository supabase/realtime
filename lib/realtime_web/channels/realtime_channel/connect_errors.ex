defmodule RealtimeWeb.RealtimeChannel.ConnectErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed WebSocket connect.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a connect: the log text and the HTTP response of the handshake.

  The HTTP response is `{status, %{error: message}}`. SDKs read the status to decide whether to retry.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @unauthorized_reasons [
    :missing_claims,
    :token_malformed,
    :invalid_token,
    :expected_header_map,
    :expected_claims_map,
    :signature_error,
    :error_generating_signer,
    :invalid_claim
  ]

  @rate_limited_reasons [:too_many_connections, :too_many_node_joins]

  @doc """
  Returns the `ClientError` with the code and text of the connect log line.

  An error that the catalog does not list is logged as `ErrorConnectingToWebsocket`.
  The log line shows the whole error.
  """
  @spec for_log(ClientError.t()) :: ClientError.t()
  def for_log(%ClientError{reason: :unknown, error: error} = client_error),
    do: %{client_error | code: "ErrorConnectingToWebsocket", log_message: error}

  def for_log(%ClientError{} = client_error), do: client_error

  @spec response(ClientError.t()) :: {status :: pos_integer(), message :: String.t()}
  def response(%ClientError{reason: :missing_api_key}), do: {401, "API key is missing"}
  def response(%ClientError{reason: :expired_token}), do: {401, "Token has expired"}
  def response(%ClientError{reason: :tenant_suspended}), do: {403, "Realtime was disabled for this tenant"}
  def response(%ClientError{reason: :tenant_not_found}), do: {404, "Tenant not found"}

  def response(%ClientError{reason: reason, message: message}) when reason in @unauthorized_reasons,
    do: {401, message}

  def response(%ClientError{reason: reason, message: message}) when reason in @rate_limited_reasons,
    do: {429, message}

  def response(%ClientError{}), do: {500, "Error connecting to Realtime"}
end
