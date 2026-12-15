defmodule RealtimeWeb.RealtimeChannel.TokenRecheckErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed token re-check. The channel re-checks its
  access token on a timer, and closes when the check fails.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for a re-check: it logs only the errors in `@logged_reasons`.

  The catalog message goes in the system push that closes the channel. It has no code.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @logged_reasons [:error_generating_signer, :unknown]

  @spec log?(ClientError.t()) :: boolean()
  def log?(%ClientError{reason: reason}), do: reason in @logged_reasons
end
