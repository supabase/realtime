defmodule RealtimeWeb.RealtimeChannel.PostgresChangesErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed postgres_changes subscribe after the
  channel joined.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for this subscribe: whether the client sees the error, and when the channel subscribes again.

  The client sees the catalog message in a system push from the `postgres_changes` extension. The channel
  stays open.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @spec push?(ClientError.t()) :: boolean()
  # The channel waits for the CDC manager. The client has no error to act on.
  def push?(%ClientError{reason: :postgres_subscribe_cdc_not_ready}), do: false
  def push?(%ClientError{}), do: true

  @doc """
  Returns the `{min, max}` seconds to wait before the channel subscribes again, or `nil` when it does not.
  """
  @spec retry_after(ClientError.t()) :: {pos_integer(), pos_integer()} | nil
  # Invalid subscription params fail the same way each time
  def retry_after(%ClientError{reason: :postgres_subscribe_invalid_params}), do: nil
  def retry_after(%ClientError{reason: :postgres_subscribe_cdc_not_ready}), do: {1, 3}
  def retry_after(%ClientError{}), do: {5, 10}
end
