defmodule Realtime.PostgresChanges.Authorizer.Relations do
  @moduledoc "Reads and caches, in the calling process, the catalog data `Authorizer` needs per relation."

  import Postgrex, only: [query: 4]

  alias Realtime.PostgresChanges.PolicyClaims

  @relations_ttl_ms 1_000

  # Several per version, so batches touching different relations don't evict each other's entries.
  @cached_per_version 4

  @doc false
  def cached(version, key, fun) do
    entries =
      case Process.get({__MODULE__, :groups}) do
        {^version, entries} -> entries
        _ -> %{}
      end

    case entries do
      %{^key => value} ->
        value

      _ ->
        value = fun.()
        entries = if map_size(entries) >= @cached_per_version, do: %{}, else: entries
        Process.put({__MODULE__, :groups}, {version, Map.put(entries, key, value)})
        value
    end
  end

  @doc false
  # Bounded by a TTL even when the fingerprint is unchanged: a grant reaching a role through
  # membership in another doesn't change it.
  def fetch_relations(conn, relids, all, cache_key, catalog) do
    now = System.monotonic_time(:millisecond)

    case Process.get({__MODULE__, :relations}) do
      {^cache_key, ^catalog, at, relations} when now - at < @relations_ttl_ms ->
        {:ok, Map.take(relations, relids)}

      _ ->
        roles = all |> Map.values() |> List.flatten() |> Enum.map(& &1.role) |> Enum.uniq()

        with {:ok, relations} <- relations(conn, all |> Map.keys() |> Enum.sort(), roles) do
          Process.put({__MODULE__, :relations}, {cache_key, catalog, now, relations})
          {:ok, Map.take(relations, relids)}
        end
    end
  end

  defp relations(conn, relids, roles) do
    sql = """
    SELECT c.oid::int8, c.relrowsecurity, a.attname::text, t.typname::text, coalesce(a.attnum = any(pk.conkey), false),
           array(SELECT r FROM unnest($2::text[]) r
                 WHERE pg_catalog.has_column_privilege(pg_catalog.to_regrole(r), c.oid, a.attnum, 'SELECT'))
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
    LEFT JOIN pg_catalog.pg_constraint pk ON pk.conrelid = c.oid AND pk.contype = 'p'
    WHERE c.oid = any($1::oid[])
    ORDER BY c.oid, a.attnum
    """

    with {:ok, %Postgrex.Result{rows: rows}} <-
           query(conn, sql, [relids, roles], cache_statement: "realtime_authorize_relations") do
      relations =
        rows
        |> Enum.chunk_by(&hd/1)
        |> Map.new(fn [[relid, rls | _] | _] = columns ->
          columns =
            Enum.map(columns, fn [_, _, name, type, pk?, selectable_by] ->
              %{name: name, type: type, pk?: pk?, roles: MapSet.new(selectable_by)}
            end)

          {relid, %{rls?: rls, columns: columns}}
        end)

      reads = PolicyClaims.read(conn, Map.keys(relations))
      {:ok, Map.new(relations, fn {relid, r} -> {relid, Map.put(r, :claim_keys, Map.get(reads, relid, :all))} end)}
    end
  end

  @doc false
  def pk_error(relation, role) do
    case Enum.filter(relation.columns, & &1.pk?) do
      [] -> "Error 400: Bad Request, no primary key"
      pks -> if Enum.all?(pks, &MapSet.member?(&1.roles, role)), do: nil, else: "Error 401: Unauthorized"
    end
  end

  @doc false
  def pk_names(relation), do: for(%{pk?: true, name: name} <- relation.columns, do: name)
end
