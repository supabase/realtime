defmodule Realtime.PostgresChanges.Replications do
  @moduledoc "Queries and steps the `PostgresChanges.BatchWorker` runs to authorize a batch from its stream."

  import Postgrex, only: [query: 3, query: 4]

  alias Realtime.PostgresChanges.Authorizer
  alias Realtime.PostgresChanges.Authorizer.Delivery
  alias Realtime.PostgresChanges.Pgoutput
  alias Realtime.PostgresChanges.Subscriptions

  @doc """
  Whether the server is new enough for Postgres Changes v2: before 15.3 pgoutput leaks a relcache
  callback each time a session starts decoding (fixed upstream in 05172f1f37).
  """
  @spec pgoutput_supported?(non_neg_integer()) :: boolean()
  def pgoutput_supported?(server_version_num), do: server_version_num >= 150_003

  @spec server_version_num(pid()) :: {:ok, non_neg_integer()} | {:error, Postgrex.Error.t()}
  def server_version_num(conn) do
    with {:ok, %Postgrex.Result{rows: [[version]]}} <-
           query(conn, "SELECT current_setting('server_version_num')::int", []),
         do: {:ok, version}
  end

  @spec terminate_backend(pid(), String.t()) ::
          {:ok, :terminated} | {:error, :slot_not_found | Postgrex.Error.t()}
  def terminate_backend(conn, slot_name) do
    case query(conn, "select active_pid from pg_replication_slots where slot_name = $1", [slot_name]) do
      {:ok, %Postgrex.Result{rows: [[backend]]}} when backend != nil ->
        with {:ok, _} <- query(conn, "select pg_terminate_backend($1)", [backend]), do: {:ok, :terminated}

      {:ok, %Postgrex.Result{}} ->
        {:error, :slot_not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @typedoc "The in-memory subscriptions by relid, with the cache key their version gives."
  @type subscriptions :: {term(), %{non_neg_integer() => [Authorizer.subscription()]}}

  @doc "The subscriptions in `table`, cached in the process until their version changes."
  @spec subscriptions(:ets.table()) :: subscriptions()
  def subscriptions(table) do
    # Read the version before the subscriptions: any later change bumps it again.
    cache_key = {table, Subscriptions.version(table)}

    case Process.get({__MODULE__, :subscriptions}) do
      {^cache_key, _subscriptions} = cached ->
        cached

      _ ->
        cached = {cache_key, Subscriptions.in_memory(table)}
        Process.put({__MODULE__, :subscriptions}, cached)
        cached
    end
  end

  @doc "The changes to subscribed tables in binary pgoutput messages."
  @spec decode([binary()], subscriptions()) :: [Pgoutput.change()]
  def decode(messages, {_cache_key, by_relid}),
    do: decode_in_process(messages, MapSet.new(Map.keys(by_relid)))

  @doc """
  Authorizes decoded changes against `subscriptions` and passes the rows to `:emit` in a task, once
  the `:previous` one has finished. Returns the task still running, if any.
  """
  @spec authorize(DBConnection.conn(), [Pgoutput.change()], subscriptions(), keyword()) ::
          {:ok, Task.t() | nil} | {:error, term()}
  def authorize(_conn, [], _subscriptions, opts), do: {:ok, opts[:previous]}

  def authorize(conn, changes, {cache_key, by_relid}, opts) do
    opts = Keyword.validate!(opts, [:catalog, :max_record_bytes, :emit, :rls_pool, previous: nil])
    rls_pool = Keyword.fetch!(opts, :rls_pool)

    with {:ok, plan} <- Authorizer.prepare(conn, changes, by_relid, rls_pool, cache_key, opts[:catalog]) do
      Delivery.deliver(plan, Keyword.fetch!(opts, :max_record_bytes), Keyword.fetch!(opts, :emit), opts[:previous])
    end
  end

  # Decoding in a process with a presized heap avoids repeated copying GCs; each change comes back
  # as one refc binary, so returning it doesn't copy.
  @max_decode_heap_words 32 * 1024 * 1024

  defp decode_in_process([], _relids), do: []

  defp decode_in_process(messages, relids) do
    parent = self()
    ref = make_ref()

    {_pid, monitor} =
      :erlang.spawn_opt(
        fn -> send(parent, {ref, Pgoutput.decode(messages, relids)}) end,
        [:monitor, min_heap_size: decode_heap_words(messages, relids)]
      )

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, _pid, reason} ->
        exit(reason)
    end
  end

  @doc false
  # min_heap_size counts words, not bytes.
  def decode_heap_words(messages, relids) do
    messages
    |> Enum.reduce(0, fn
      <<action, relid::32, _::binary>> = message, bytes when action in [?I, ?U, ?D] ->
        if MapSet.member?(relids, relid), do: bytes + byte_size(message), else: bytes

      message, bytes ->
        bytes + byte_size(message)
    end)
    |> div(:erlang.system_info(:wordsize))
    |> min(@max_decode_heap_words)
  end

  # The catalog fingerprint includes policies so a policy change regroups on the next batch.
  @fingerprint """
  concat((
    SELECT md5(string_agg(concat_ws(',', c.oid, c.relrowsecurity, c.relacl,
                                    a.attnum, a.attname, a.atttypid, a.attacl, pk.conkey),
                          ';' ORDER BY c.oid, a.attnum))
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    LEFT JOIN pg_catalog.pg_constraint pk ON pk.conrelid = c.oid AND pk.contype = 'p'
    WHERE c.oid = any($2::oid[])
  ), (
    WITH RECURSIVE reach(relid) AS (
      SELECT r FROM unnest($2::oid[]) r
      UNION
      SELECT d.refobjid
      FROM reach
      JOIN pg_catalog.pg_class c ON c.oid = reach.relid AND c.relrowsecurity
      JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid
      JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_policy'::regclass AND d.objid = p.oid
       AND d.refclassid = 'pg_catalog.pg_class'::regclass AND d.refobjid <> c.oid
    )
    SELECT md5(string_agg(concat_ws(',', c.oid, c.relkind, c.relrowsecurity, p.oid, p.polcmd, p.polpermissive,
                                    p.polroles::text, p.polqual::text, p.polwithcheck::text,
                                    (SELECT string_agg(concat_ws(':', f.oid, f.prolang, f.provolatile, f.prosecdef,
                                                                 f.proconfig::text, f.prosrc), ';' ORDER BY f.oid)
                                     FROM pg_catalog.pg_depend d
                                     JOIN pg_catalog.pg_proc f ON f.oid = d.refobjid
                                     WHERE d.classid = 'pg_catalog.pg_policy'::regclass AND d.objid = p.oid
                                       AND d.refclassid = 'pg_catalog.pg_proc'::regclass)),
                          ';' ORDER BY c.oid, p.oid))
    FROM reach
    JOIN pg_catalog.pg_class c ON c.oid = reach.relid
    LEFT JOIN pg_catalog.pg_policy p ON p.polrelid = c.oid
  ))
  """

  # A commit reaches the WAL before the writer leaves the proc array, so a streamed transaction can
  # still be invisible. xip misses xids at or past xmax, so the horizon is checked too; age()
  # compares correctly across wraparound.
  @settle """
  WITH s AS (SELECT pg_current_snapshot() AS snap)
  SELECT NOT EXISTS (
           SELECT 1
           FROM unnest($1::bigint[]) u(x)
           WHERE u.x::text::xid = ANY (ARRAY(SELECT pg_snapshot_xip(s.snap)::xid))
              OR age(u.x::text::xid) <= age(pg_snapshot_xmax(s.snap)::xid)
         ),
         #{@fingerprint},
         current_setting('synchronous_standby_names') <> ''
  FROM s
  """

  @doc """
  Whether every transaction in `xids` is visible to new snapshots, the catalog fingerprint of
  `relids`, and whether a COMMIT can wait for a synchronous standby, in one round trip.
  """
  @spec settle(DBConnection.conn(), [non_neg_integer()], [non_neg_integer()]) ::
          {:ok, %{visible?: boolean(), catalog: String.t() | nil, synchronous_standby: boolean()}}
          | {:error, Postgrex.Error.t() | DBConnection.ConnectionError.t()}
  def settle(conn, xids, relids) do
    with {:ok, %Postgrex.Result{rows: [[visible?, catalog, synchronous_standby]]}} <-
           query(conn, @settle, [xids, relids], cache_statement: "realtime_settle"),
         do: {:ok, %{visible?: visible?, catalog: catalog, synchronous_standby: synchronous_standby}}
  end

  # A walsender's sync priority is set when it starts streaming, so before that it reads as async.
  @ack_cap """
  WITH me AS (
    SELECT r.pid, r.state, r.sync_state
    FROM pg_catalog.pg_replication_slots s
    JOIN pg_catalog.pg_stat_replication r ON r.pid = s.active_pid
    WHERE s.slot_name = $1
  )
  SELECT current_setting('synchronous_standby_names') <> '',
         (SELECT state FROM me),
         (SELECT sync_state FROM me),
         (SELECT min(o.flush_lsn - '0/0')
          FROM pg_catalog.pg_stat_replication o
          WHERE o.sync_state <> 'async'
            AND o.pid NOT IN (SELECT pid FROM me)
            AND o.application_name <> ALL ($2::text[]))
  """

  # Realtime's own replication connections acknowledge what they receive, so they are no standby.
  @not_standbys ~w(realtime_postgres_changes realtime_replication_connection)

  @doc """
  Whether synchronous_standby_names is set, and how far the stream on `slot_name` may
  acknowledge: `nil` when no commit can wait for it, else the lowest position the other
  synchronous standby candidates have flushed, 0 with none. `:unknown` until its walsender streams.
  """
  @spec ack_cap(DBConnection.conn(), String.t()) ::
          {:ok, %{synchronous_standby: boolean(), cap: nil | non_neg_integer() | :unknown}}
          | {:error, Postgrex.Error.t() | DBConnection.ConnectionError.t()}
  def ack_cap(conn, slot_name) do
    with {:ok, %Postgrex.Result{rows: [[synchronous_standby, state, sync_state, flushed]]}} <-
           query(conn, @ack_cap, [slot_name, @not_standbys], cache_statement: "realtime_ack_cap"),
         do:
           {:ok, %{synchronous_standby: synchronous_standby, cap: cap(synchronous_standby, state, sync_state, flushed)}}
  end

  defp cap(false, _state, _sync_state, _flushed), do: nil
  defp cap(true, state, _sync_state, _flushed) when state not in ["catchup", "streaming"], do: :unknown
  defp cap(true, _state, "async", _flushed), do: nil
  defp cap(true, _state, _sync_state, nil), do: 0
  defp cap(true, _state, _sync_state, flushed), do: Decimal.to_integer(flushed)
end
