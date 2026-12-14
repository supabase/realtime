defmodule RealtimeWeb.RealtimeChannel.TokenRecheckErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed token re-check. The channel re-checks its
  access token on a timer, and closes when the check fails.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a re-check: it logs only the errors in `@logged_reasons`, and it sends an error it does not list as
  the error converted to text.

  The message goes in the system push that closes the channel. It has no code.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @logged_reasons [:error_generating_signer]

  @catalog_message_reasons [:missing_claims, :expired_token, :token_malformed, :invalid_exp, :error_generating_signer]

  @spec log?(ClientError.t()) :: boolean()
  def log?(%ClientError{reason: reason}), do: reason in @logged_reasons

  @spec message(ClientError.t()) :: String.t()
  def message(%ClientError{reason: reason, message: message}) when reason in @catalog_message_reasons, do: message
  def message(%ClientError{error: {:error, term}}) when is_binary(term), do: term
  def message(%ClientError{error: {:error, term}}), do: inspect(term, pretty: true)
end
