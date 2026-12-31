defmodule Realtime.PostgresChanges.Validations do
  @moduledoc """
  Caches subscription validation results for `@ttl_ms`, so many joins with the same table, role
  and filters share one `realtime.check_subscription` call instead of each using a pool connection.
  """

  require Cachex.Spec

  @ttl_ms 5_000

  def child_spec(_opts) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Cachex, :start_link, [__MODULE__, [expiration: Cachex.Spec.expiration(default: @ttl_ms)]]}
    }
  end

  @doc "Returns the cached result for `{scope, key}`, or runs `fun` and caches it on `{:ok, _}`."
  @spec fetch(term(), term(), (-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def fetch(scope, key, fun) do
    with {:ok, nil} <- Cachex.get(__MODULE__, {scope, key}),
         {:ok, result} <- fun.() do
      Cachex.put(__MODULE__, {scope, key}, result)
      {:ok, result}
    end
  end
end
