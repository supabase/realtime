defmodule RealtimeWeb.RealtimeChannel.PostgresChangesErrors do
  @moduledoc """
  Overrides the `RealtimeWeb.ErrorCatalog` behaviour for a failed postgres_changes subscribe after the
  channel joined.

  The catalog gives each error its code, message and log rules. This module holds only what is different
  for this subscribe: which errors the channel retries.

  The channel pushes the catalog message in a system push from the `postgres_changes` extension. The channel
  stays open.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @spec retry?(ClientError.t()) :: boolean()
  # Invalid subscription params fail the same way each time
  def retry?(%ClientError{reason: :postgres_subscribe_invalid_params}), do: false
  def retry?(%ClientError{}), do: true
end
