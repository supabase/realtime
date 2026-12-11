defmodule Realtime.Tenants.PolicyEvalCache do
  @moduledoc """
  Caches a tenant's `PolicyEval.Snapshot`

  Done so it's loaded once  per `refresh_after` rather than once per join,
  loaded by `Realtime.Tenants.PolicyEvalLoader`.

  One cache per node, no cross-node propagation (for now): `get_read_authorizations/4` and
  `get_write_authorizations/4` (`Realtime.Tenants.Authorization`) either run locally or dispatch the
  entire call via `GenRpc` to the node holding the tenant's `db_conn`, so by the time anything calls
  `fetch/2` it's already running on the one node that owns that connection. There's no second node
  that would ever need this tenant's entry.

  Every entry follows one freshness rule, by its age (`Entry.age_ms/1`), with two limits:

    * younger than `refresh_after`: `fetch/2` answers from it
    * between `refresh_after` and `max_age`: `fetch/2` answers from it, and one background refresh
      starts
    * older than `max_age`: the entry has expired from the cache, so the next `fetch/2` loads. Callers
      that arrive while it loads share that one load

  An entry's age counts from when its load started, and every entry is stored with `max_age` as its
  expiry.

  A failed load is cached too, as `{:error, reason}` for `retry_after`. Cachex stores nothing for a
  failed fallback, so on a saturated connection pool every check would otherwise try a load of its
  own. `fetch/2` returns that cached failure as an error to the caller that loaded and to the ones
  after it, until `retry_after` has passed.

  A background refresh is claimed with a cache entry of its own per snapshot entry
  (`{:refresh, tenant_id, entry.id}`): only the caller that created the claim starts the refresh,
  however many callers see the old entry. The claim expires after `retry_after`, so a failed refresh
  is tried again by the next caller that sees the still-old entry, then. A refresh never waits for a
  connection (`PolicyEvalLoader.load/2`), so it can't compete with a real check for one, and a failed
  one keeps the old entry.

  The three times are read from the application environment on each call
  (`:policy_eval_snapshot_refresh_after`, `:policy_eval_snapshot_max_age` and
  `:policy_eval_snapshot_retry_after`).

  Besides that, `reload/3` replaces an entry early, at most once per entry: shadow mode calls it on a
  mismatch, to tell a snapshot that went stale within the cache's limits from a real mismatch.

  Enforce mode (`Realtime.Tenants.PolicyEvalEnforce`) decides with the same entries. Its callers wait
  for the answer, so its load on a miss waits for a connection (`fetch/3` with `queue: true`). While
  the tenant's database must not get more work, it only takes an entry the cache holds (`cached/1`).
  """
  require Cachex.Spec

  alias PolicyEval.Snapshot
  alias Realtime.Telemetry
  alias Realtime.Tenants.PolicyEvalLoader

  defmodule Entry do
    @moduledoc """
    A cached snapshot and what the cache knows about it:

      * `loaded_at`: `System.monotonic_time(:millisecond)` taken before the load started, so the
        entry's age is never shorter than the time since its schema was read
      * `load_reason`: `:mismatch` when `reload/3` loaded it, `:ttl` for every other load: a miss or
        a refresh. `reload/3` only replaces a `:ttl` entry, which is what bounds the extra loads
      * `id`: tells two entries apart, so callers that decided with the same entry share one reload
    """
    @enforce_keys [:snapshot, :loaded_at, :load_reason, :id]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            snapshot: Snapshot.t(),
            loaded_at: integer(),
            load_reason: :ttl | :mismatch,
            id: reference()
          }

    @doc """
    The time to take before a load starts and to pass to `new/3` once it is done.

    If we ever started sharing these cross node, we gotta be careful as monotonic time isn't cross
    node safe, from the [docs](https://www.erlang.org/doc/apps/erts/erlang.html#monotonic_time/0):

    > Different runtime system instances will use different unspecified points in time as base for
    > their Erlang monotonic clocks. That is, it is pointless comparing monotonic times from different
    > runtime system instances.
    """
    @spec now() :: integer()
    def now, do: System.monotonic_time(:millisecond)

    @spec new(Snapshot.t(), :ttl | :mismatch, integer()) :: t()
    def new(snapshot, load_reason, started_at),
      do: %__MODULE__{snapshot: snapshot, loaded_at: started_at, load_reason: load_reason, id: make_ref()}

    @doc "How long ago the entry's load started, in milliseconds."
    @spec age_ms(t()) :: non_neg_integer()
    def age_ms(%__MODULE__{loaded_at: loaded_at}), do: now() - loaded_at
  end

  def child_spec(_) do
    %{
      id: __MODULE__,
      start: {Cachex, :start_link, [__MODULE__, [expiration: Cachex.Spec.expiration(default: max_age())]]}
    }
  end

  @doc """
  Returns the tenant's cached entry, loading it through `PolicyEvalLoader.load/2` on a miss, see the
  moduledoc for what happens by its age.

  `db_conn` is whatever connection the caller already has for the tenant; this module has no opinion
  on how it was obtained. `{:error, _}` can also come from Cachex itself (cache not running, the
  fallback crashing), not just a failed load — handled the same way either way.

  Option `queue:` (default `false`) is for the load on a miss: with `true` it waits for a connection,
  for callers that wait for the answer. Callers that arrive during a load share it, whichever of them
  started it. A background refresh never waits for a connection.
  """
  @spec fetch(DBConnection.conn(), String.t(), queue: boolean()) :: {:ok, Entry.t()} | {:error, term()}
  def fetch(db_conn, tenant_id, opts \\ []) do
    queue? = Keyword.get(opts, :queue, false)

    result =
      __MODULE__
      |> Cachex.fetch(tenant_id, fn _key -> load(db_conn, tenant_id, queue?) end)
      |> fetch_result()

    with {:ok, entry} <- result do
      if Entry.age_ms(entry) >= refresh_after(), do: refresh_in_background(db_conn, tenant_id, entry)
      {:ok, entry}
    end
  end

  @doc """
  Returns the tenant's entry only if the cache holds one, whatever its age within `max_age`. It loads
  nothing and starts no refresh, for a caller that must not add work for the tenant's database.
  """
  @spec cached(String.t()) :: {:ok, Entry.t()} | {:error, :not_cached}
  def cached(tenant_id) do
    case Cachex.get(__MODULE__, tenant_id) do
      {:ok, %Entry{} = entry} -> {:ok, entry}
      _nothing_or_a_cached_failure -> {:error, :not_cached}
    end
  end

  @doc """
  Loads the tenant's snapshot again, caches it as a `:mismatch` entry and returns it.

  `decided_with` is the entry the mismatching decision came from, and must be a `:ttl` one. Callers
  that pass the same `decided_with` share one load, also after it finished: a reconnect after a
  policy change mismatches on many joins at once, and all of them get the same new entry to decide
  again with. A `:mismatch` entry is never reloaded, so a tenant costs at most one extra load per `:ttl`
  entry, however many of its decisions mismatch.

  A failed load replaces nothing and isn't cached.
  """
  @spec reload(DBConnection.conn(), String.t(), Entry.t()) :: {:ok, Entry.t()} | {:error, term()}
  def reload(db_conn, tenant_id, %Entry{load_reason: :ttl} = decided_with) do
    # Keyed by the entry the callers decided with. Cachex.fetch/3 runs the fallback once per key and
    # makes concurrent calls for that key wait for its result, so they all share one load; latecomers
    # get the cached result for as long as the entry lives instead of loading again.
    __MODULE__
    |> Cachex.fetch({:reload, tenant_id, decided_with.id}, fn _key ->
      case load_entry(db_conn, tenant_id, :mismatch) do
        {:ok, entry} ->
          opts = [expire: remaining(entry)]
          Cachex.put(__MODULE__, tenant_id, entry, opts)
          {:commit, entry, opts}

        {:error, _} = error ->
          {:ignore, error}
      end
    end)
    |> fetch_result()
  end

  @doc "Evicts a tenant's cached snapshot on this node, forcing the next `fetch/2` to reload."
  @spec invalidate(String.t()) :: :ok
  def invalidate(tenant_id) do
    Cachex.del(__MODULE__, tenant_id)
    :ok
  end

  # Cachex.fetch/3's fallback result for a load: the entry with its own expiry, or the failure for
  # retry_after.
  defp load(db_conn, tenant_id, queue?) do
    case load_entry(db_conn, tenant_id, :ttl, queue?) do
      {:ok, entry} -> {:commit, entry, expire: remaining(entry)}
      {:error, _} = error -> {:commit, error, expire: retry_after()}
    end
  end

  # The start time is taken before the load: whatever the load reads is at least as old as that.
  # Only the load on a miss can wait for a connection, see fetch/3.
  defp load_entry(db_conn, tenant_id, load_reason, queue? \\ false) do
    started_at = Entry.now()

    loaded =
      if queue?,
        do: PolicyEvalLoader.load(db_conn, tenant_id, queue: true),
        else: PolicyEvalLoader.load(db_conn, tenant_id)

    with {:ok, snapshot} <- loaded do
      {:ok, Entry.new(snapshot, load_reason, started_at)}
    end
  end

  # What is left of max_age for an entry, at least 1: Cachex takes an expiry of 0 or less as an error
  # (shouldn't happen, but better safe than sorry)
  defp remaining(entry), do: max(max_age() - Entry.age_ms(entry), 1)

  defp refresh_in_background(db_conn, tenant_id, entry) do
    if claim_refresh(tenant_id, entry) do
      Task.Supervisor.start_child(Realtime.TaskSupervisor, fn -> refresh(db_conn, tenant_id) end)
    end

    :ok
  end

  # Claims the background refresh of `entry`: true for exactly one of the callers that see it.
  #
  # An entry past refresh_after is still a cache hit, so Cachex.fetch/3 on the tenant's key shares
  # nothing between its callers, and each of them would start a load of its own. The claim is a cache
  # entry of its own, keyed by the entry it is for. Cachex.fetch/3 runs the fallback once per key and
  # returns `:commit` only to the caller it ran it for. Callers at the same time and after it get
  # `:ok`. reload/3 shares its load the same way. The stored value is never read.
  #
  # The claim expires after retry_after. After a refresh that worked, callers see the new entry and
  # never ask for this claim again. A failed one keeps the old entry, and the next caller that sees it
  # once the claim has expired claims again, so retry_after is the time between two attempts.
  defp claim_refresh(tenant_id, %Entry{id: id}) do
    claim = fn _key -> {:commit, :claimed, expire: retry_after()} end
    match?({:commit, _}, Cachex.fetch(__MODULE__, {:refresh, tenant_id, id}, claim))
  end

  # PolicyEvalLoader.load/2 doesn't queue for a connection: a refresh is work nobody is waiting on and
  # must never compete with a real check for one. A failed one keeps the old entry.
  defp refresh(db_conn, tenant_id) do
    result =
      try do
        case load_entry(db_conn, tenant_id, :ttl) do
          {:ok, entry} ->
            Cachex.put(__MODULE__, tenant_id, entry, expire: remaining(entry))
            :ok

          {:error, _} ->
            :error
        end
      rescue
        _ -> :error
      end

    Telemetry.execute([:realtime, :tenants, :policy_eval, :snapshot_refresh], %{count: 1}, %{
      tenant: tenant_id,
      result: result
    })
  end

  defp fetch_result({tag, %Entry{} = entry}) when tag in [:commit, :ok], do: {:ok, entry}
  # A cached failed load, see the moduledoc.
  defp fetch_result({tag, {:error, _} = error}) when tag in [:commit, :ok], do: error
  defp fetch_result({:ignore, error}), do: error
  defp fetch_result({:error, _} = error), do: error

  defp refresh_after, do: Application.fetch_env!(:realtime, :policy_eval_snapshot_refresh_after)
  defp max_age, do: Application.fetch_env!(:realtime, :policy_eval_snapshot_max_age)
  defp retry_after, do: Application.fetch_env!(:realtime, :policy_eval_snapshot_retry_after)
end
