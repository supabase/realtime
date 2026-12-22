defmodule Realtime.PostgresChanges.Subscriptions do
  @moduledoc "Postgres Changes v2 subscriptions, kept in a per-tenant ETS table instead of `realtime.subscription`."
  use Realtime.Logs

  alias Realtime.PostgresChanges.Validations

  import Postgrex, only: [query: 3, query: 4]

  @type conn() :: Postgrex.conn()
  @type filter :: {column :: binary, op :: binary, value :: binary, negate :: boolean}
  @type subscription_params ::
          {action_filter :: binary, schema :: binary, table :: binary, [filter], selected_columns :: [binary] | nil}
  @type subscription_list :: [
          %{id: binary, claims: map, subscription_params: subscription_params}
        ]

  @doc """
  Validates the subscriptions and stores them in `table`, all or nothing. If resubscribing an id
  fails validation, its entries are removed so the earlier claims stop receiving changes.
  """
  @spec create_in_memory(conn(), String.t(), subscription_list, :ets.tid(), pid(), pid()) ::
          {:ok, [map()]}
          | {:error,
             Exception.t()
             | {:exit, term}
             | {:database_timeout, Exception.t()}
             | {:subscription_insert_failed, String.t()}}
  def create_in_memory(conn, publication, subscription_list, table, manager, caller) do
    case validate_in_memory(conn, publication, subscription_list, table, node(caller)) do
      {:ok, validated} ->
        for {id, subs} <- Enum.reverse(validated) do
          Enum.each(subs, &put_in_memory(table, &1))
          drop_stale(table, UUID.string_to_binary!(id), subs)
          send(manager, {:subscribed, {caller, id}})
        end

        {:ok, Enum.flat_map(validated, &elem(&1, 1))}

      error ->
        delete_in_memory(table, Enum.map(subscription_list, &UUID.string_to_binary!(&1.id)))
        error
    end
  end

  defp validate_in_memory(conn, publication, subscription_list, table, node) do
    Enum.reduce_while(subscription_list, {:ok, []}, fn %{id: id} = subscription, {:ok, acc} ->
      case validate_cached(conn, publication, subscription, table) do
        {:ok, %{rows: [_ | _] = rows}} -> {:cont, {:ok, [{id, entries(subscription, rows, node)} | acc]}}
        result -> {:halt, {:error, validation_error(result, subscription.subscription_params)}}
      end
    end)
  rescue
    e in DBConnection.ConnectionError -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp validate_cached(conn, publication, %{claims: %{"role" => role} = claims} = subscription, table)
       when is_binary(role) do
    params = subscription.subscription_params
    Validations.fetch(table, {publication, role, params}, fn -> validate(conn, publication, claims, params) end)
  end

  # A non-string role would be read as a role oid and break every later batch.
  defp validate_cached(_conn, _publication, _subscription, _table),
    do: {:error, %ArgumentError{message: "claims role must be a string"}}

  # One entry per table the subscription matches.
  defp entries(%{id: id, claims: claims, subscription_params: params}, rows, node) do
    {action_filter, _schema, _table, _filters, _selected} = params

    entry = %{
      id: UUID.string_to_binary!(id),
      claims: claims,
      claims_json: Jason.encode!(claims),
      role: claims["role"],
      action_filter: action_filter,
      node: node
    }

    for [relid, %{"filters" => filters, "selected_columns" => selected}] <- rows,
        do: Map.merge(entry, %{relid: relid, filters: filters, selected_columns: selected})
  end

  defp validation_error({:ok, _no_tables}, params) do
    {:subscription_insert_failed,
     "Unable to subscribe to changes with given parameters. Please check Realtime is enabled for the given connect parameters: [#{params_to_log(params)}]"}
  end

  defp validation_error({:error, exception}, params) do
    if database_timeout?(exception) do
      {:database_timeout, exception}
    else
      {:subscription_insert_failed,
       "Unable to subscribe to changes with given parameters. An exception happened so please check your connect parameters: [#{params_to_log(params)}]. Exception: #{Exception.message(exception)}"}
    end
  end

  # New claims may validate for fewer tables; entries left for the others would keep the old claims.
  defp drop_stale(table, bin_id, subs) do
    keep = MapSet.new(subs, &{bin_id, &1.relid, {&1.filters, &1.action_filter, &1.selected_columns}})

    stale =
      table
      |> :ets.select([{{{bin_id, :"$1", :"$2"}, :_}, [], [{{bin_id, :"$1", :"$2"}}]}])
      |> Enum.reject(&MapSet.member?(keep, &1))

    if stale != [] do
      Enum.each(stale, &:ets.delete(table, &1))
      bump(table)
    end
  end

  @doc """
  A subscriptions table keyed like `realtime.subscription`'s unique index. An ordered_set, since a
  bag keyed by relation would make each insert walk every subscriber of that table.
  """
  @spec new_table() :: :ets.tid()
  def new_table do
    table = :ets.new(__MODULE__, [:public, :ordered_set, read_concurrency: true, write_concurrency: true])
    :ets.insert(table, {:version, :atomics.new(1, signed: false)})
    table
  end

  defp put_in_memory(table, sub) do
    :ets.insert(table, {{sub.id, sub.relid, {sub.filters, sub.action_filter, sub.selected_columns}}, sub})
    bump(table)
  end

  @spec delete_in_memory(:ets.tid(), [binary()]) :: :ok
  def delete_in_memory(table, bin_ids) do
    Enum.each(bin_ids, &:ets.select_delete(table, [{{{&1, :_, :_}, :_}, [], [true]}]))
    bump(table)
  end

  @doc "Removes every subscription in `table`."
  @spec clear(:ets.tid()) :: :ok
  def clear(table) do
    :ets.select_delete(table, [{{{:_, :_, :_}, :_}, [], [true]}])
    bump(table)
  end

  @doc "The subscriptions' version, bumped on every change. Read it before reading the subscriptions."
  @spec version(:ets.tid()) :: non_neg_integer()
  def version(table), do: :atomics.get(:ets.lookup_element(table, :version, 2), 1)

  @doc "The relation oids anyone in `table` is subscribed to."
  @spec relids(:ets.tid()) :: MapSet.t(non_neg_integer())
  def relids(table), do: table |> :ets.select([{{{:_, :"$1", :_}, :_}, [], [:"$1"]}]) |> MapSet.new()

  defp bump(table), do: :atomics.add(:ets.lookup_element(table, :version, 2), 1, 1)

  @doc "Subscriptions in `table` grouped by relation oid."
  @spec in_memory(:ets.tid()) :: %{non_neg_integer() => [map()]}
  def in_memory(table) do
    :ets.foldl(
      fn
        {{_id, relid, _shape}, sub}, acc -> Map.update(acc, relid, [sub], &[sub | &1])
        {key, _}, acc when is_atom(key) -> acc
      end,
      %{},
      table
    )
  end

  defp validate(conn, publication, claims, subscription_params) do
    sql = "with candidates as (
        select pub.schemaname, pub.tablename
        from pg_publication_tables pub
        where pub.pubname = $1
          and pub.schemaname like (case $2 when '*' then '%' else $2 end) escape ''
          and pub.tablename like (case $3 when '*' then '%' else $3 end) escape ''
     ),
     sub_tables as (
        select format('%I.%I', c.schemaname, c.tablename)::regclass entity
        from candidates c
        where ($2 = '*' or c.schemaname = $2 or not exists (select 1 from candidates e where e.schemaname = $2))
          and ($3 = '*' or c.tablename = $3 or not exists (select 1 from candidates e where e.tablename = $3))
     )
     select sub_tables.entity::oid::int8,
            realtime.check_subscription(
              sub_tables.entity,
              $4,
              (select coalesce(
                        array_agg(row(c, o::realtime.equality_op, v, n)::realtime.user_defined_filter),
                        '{}'::realtime.user_defined_filter[])
               from unnest($5::text[], $6::text[], $7::text[], $8::boolean[]) as f(c, o, v, n)),
              $9
            )
     from sub_tables"

    {_action_filter, schema, table, filters, selected_columns} = subscription_params

    query(
      conn,
      sql,
      [
        publication,
        schema,
        table,
        claims,
        Enum.map(filters, &elem(&1, 0)),
        Enum.map(filters, &elem(&1, 1)),
        Enum.map(filters, &elem(&1, 2)),
        Enum.map(filters, &elem(&1, 3)),
        selected_columns
      ],
      cache_statement: "realtime_subscription_validate"
    )
  end

  # A statement_timeout cancel or a DBConnection deadline disconnect both mean the database is slow.
  defp database_timeout?(%DBConnection.ConnectionError{}), do: true
  defp database_timeout?(%Postgrex.Error{postgres: %{code: :query_canceled}}), do: true
  defp database_timeout?(_), do: false

  defp params_to_log({action_filter, schema, table, filters, selected_columns}) do
    [event: action_filter, schema: schema, table: table, filters: filters, select: selected_columns]
    |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{to_log(v)}" end)
  end

  @spec fetch_publication_tables(conn(), String.t()) ::
          {:ok, %{({String.t()} | {String.t(), String.t()}) => [integer()]}} | {:error, term()}
  def fetch_publication_tables(conn, publication) do
    sql = "select
    schemaname, tablename, format('%I.%I', schemaname, tablename)::regclass as oid
    from pg_publication_tables where pubname = $1"

    case query(conn, sql, [publication]) do
      {:ok, %{columns: ["schemaname", "tablename", "oid"], rows: rows}} ->
        oids =
          rows
          |> Enum.reduce(%{}, fn [schema, table, oid], acc ->
            Map.put(acc, {schema, table}, [oid])
            |> Map.update({schema}, [oid], &[oid | &1])
            |> Map.update({"*"}, [oid], &[oid | &1])
          end)
          |> Map.new(fn {k, v} -> {k, Enum.sort(v)} end)

        {:ok, oids}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_result, other}}
    end
  catch
    :exit, reason ->
      {:error, {:exit, reason}}
  end

  # Shared with v1. Move the parser and its tests here when v1 is removed.
  @spec parse_subscription_params(map()) :: {:ok, subscription_params} | {:error, binary()}
  defdelegate parse_subscription_params(params), to: Extensions.PostgresCdcRls.Subscriptions
end
