defmodule RealtimeWeb.RealtimeChannel.AccessTokenErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed access token refresh.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a refresh: it logs only the errors in `@logged_reasons`, it replaces some messages, and it sends an error
  it does not list as the inspected error.

  The message goes in the system push that closes the channel. It has no code.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @logged_reasons [:query_canceled, :missing_partition, :signature_error, :error_generating_signer]

  @catalog_message_reasons [
    :unauthorized,
    :expired_token,
    :missing_claims,
    :invalid_claim,
    :invalid_exp,
    :token_malformed,
    :unable_to_set_policies,
    :tenant_database_unavailable,
    :rpc_timeout,
    :rpc_error,
    :signature_error,
    :error_generating_signer
  ]

  @spec log?(ClientError.t()) :: boolean()
  def log?(%ClientError{reason: reason}), do: reason in @logged_reasons

  @spec message(ClientError.t(), channel_name :: String.t()) :: String.t()
  def message(%ClientError{reason: :read_permissions_revoked, message: message}, channel_name),
    do: "#{message}: #{channel_name}"

  def message(%ClientError{reason: :query_canceled}, _channel_name), do: "Query was cancelled, please try again"

  def message(%ClientError{reason: :missing_partition}, _channel_name),
    do: "Realtime was unable to connect to the project database"

  def message(%ClientError{reason: reason, message: message}, _channel_name) when reason in @catalog_message_reasons,
    do: message

  def message(%ClientError{error: {:error, term}}, _channel_name), do: inspect(term)
end
