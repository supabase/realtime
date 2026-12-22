defmodule Realtime.PostgresChanges.Authorizer do
  @moduledoc """
  Authorizes a batch of decoded pgoutput changes against in-memory subscriptions. Subscribers
  sharing a relation, role, filters and read claims form a group that gets one RLS check.
  """

  use Realtime.Logs

  import Postgrex, only: [query: 4]

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.Authorizer.Checks.Jobs
  alias Realtime.PostgresChanges.Authorizer.Layout
  alias Realtime.PostgresChanges.Authorizer.Relations
  alias Realtime.PostgresChanges.Authorizer.Rows

  # About a second's worth.
  @comparisons_per_call 250_000

  @type subscription :: %{
          id: binary(),
          relid: non_neg_integer(),
          claims: map(),
          claims_json: String.t(),
          role: String.t(),
          filters: [map()],
          action_filter: String.t(),
          selected_columns: [String.t()] | nil,
          node: node()
        }

  @typedoc "Where RLS checks run: the tenant's `Connect` pool, possibly on another node."
  @type rls_pool :: %{
          pool: pid(),
          concurrency: pos_integer(),
          tenant_id: String.t(),
          statement_timeout: pos_integer()
        }

  @typedoc "A batch `prepare/6` read and decoded, for `Delivery.deliver/4`."
  @type plan :: map()

  @doc """
  Reads the relations and decodes the batch into a plan for `Delivery.deliver/4`. Grouping is
  cached under `cache_key`, which must change whenever the subscriptions do.
  """
  @spec prepare(
          DBConnection.conn(),
          [Realtime.PostgresChanges.Pgoutput.change()],
          %{non_neg_integer() => [subscription()]},
          rls_pool(),
          term(),
          String.t()
        ) :: {:ok, plan()} | {:error, term()}
  def prepare(conn, changes, all, rls_pool, cache_key, catalog) do
    relids = changes |> Enum.map(fn {_json, meta} -> meta.relid end) |> Enum.uniq() |> Enum.sort()
    subscriptions = Map.take(all, relids)
    metas = changes |> Enum.map(&elem(&1, 1)) |> List.to_tuple()

    with {:ok, relations} <- Relations.fetch_relations(conn, Map.keys(subscriptions), all, cache_key, catalog),
         {_groups, layout, emission} =
           Relations.cached(cache_key, {relids, relations}, fn ->
             groups = Layout.groups(subscriptions, relations)
             layout = Layout.layout(groups, relations)
             {groups, layout, Layout.emission(groups, layout, relations)}
           end),
         {:ok, plan} <- allowed(conn, changes, metas, layout, rls_pool) do
      {:ok, Map.merge(plan, %{metas: metas, relations: relations, emission: emission, rls_pool: rls_pool})}
    end
  end

  defp allowed(_conn, _changes, _metas, %{classes_by_relid: classes}, _rls_pool) when map_size(classes) == 0,
    do: {:ok, %{decoded: %{}, passing: [], row_sets: %{}, checks: %{}}}

  # A failed query is left for the worker to retry.
  defp allowed(conn, changes, metas, layout, rls_pool) do
    with {:ok, decoded} <- decode(conn, changes, layout, rls_pool.tenant_id) do
      classes = classes(metas, decoded, layout)
      {row_sets, checks} = Jobs.check_jobs(classes, &Map.fetch!(decoded, &1))
      {:ok, %{decoded: decoded, passing: passing(classes, layout), row_sets: row_sets, checks: checks}}
    end
  end

  defp decode(conn, changes, layout, tenant_id) do
    changes
    |> Enum.with_index(fn {json, meta}, idx -> {idx, json, meta.relid} end)
    |> decode_calls(layout.compared)
    |> decode_all(conn, layout.wire_sets, tenant_id)
  end

  defp decode_all(calls, conn, wire_sets, tenant_id) do
    Enum.reduce_while(calls, {:ok, %{}}, fn call, {:ok, acc} ->
      case decode_call(conn, call, wire_sets, tenant_id) do
        {:ok, decoded} -> {:cont, {:ok, Map.merge(acc, decoded)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # A filter other than `eq` is compared with every change of its relation, so that product bounds
  # a call: in one, a bulk write to a table with many such filters runs past the query timeout.
  defp decode_calls(changes, compared) do
    Enum.chunk_while(
      changes,
      {[], 0},
      fn {_idx, _json, relid} = change, {call, comparisons} ->
        more = Map.get(compared, relid, 0)

        if call != [] and comparisons + more > @comparisons_per_call,
          do: {:cont, Enum.reverse(call), {[change], more}},
          else: {:cont, {[change | call], comparisons + more}}
      end,
      fn {call, _comparisons} -> {:cont, Enum.reverse(call), nil} end
    )
  end

  # A call that is rejected runs again per relation, so only a relation whose changes or filters
  # can't be read loses them. They are dropped, as they would fail the same way on every retry.
  defp decode_call(conn, call, wire_sets, tenant_id) do
    with {:rejected, message} <- decode_batch(conn, call, wire_sets) do
      case call |> Enum.group_by(&elem(&1, 2)) |> Map.values() do
        [_one_relation] ->
          log_error("DecodeBatchFailed", "#{length(call)} changes not delivered: #{message}")
          PostgresChanges.undelivered(tenant_id, :decode_failed)
          {:ok, %{}}

        by_relation ->
          decode_all(by_relation, conn, wire_sets, tenant_id)
      end
    end
  end

  defp decode_batch(conn, call, wire_sets) do
    sql =
      ~s|SELECT change_idx, names, "values", old_names, old_values, keys, filter_set_idxs FROM realtime.decode_batch($1, $2)|

    with {:ok, %Postgrex.Result{rows: rows}} <-
           query(conn, sql, [Enum.map(call, &elem(&1, 1)), wire_sets], cache_statement: "realtime_decode_batch"),
         do: decoded(rows, call)
  end

  # decode_batch reports what it can't read as a row, so it is told apart from a failed query.
  defp decoded([[-1, [message] | _]], _call), do: {:rejected, message}

  defp decoded(rows, call) do
    idxs = call |> Enum.map(&elem(&1, 0)) |> List.to_tuple()

    {:ok,
     Map.new(rows, fn [position, names, values, old_names, old_values, keys, sets] ->
       {elem(idxs, position),
        %{new: Enum.zip(names, values), old: Enum.zip(old_names, old_values), keys: keys, sets: sets}}
     end)}
  end

  # Each class with the changes that pass its filters and actions, deletes apart.
  defp classes(metas, decoded, layout) do
    decoded_idxs = decoded |> Map.keys() |> Enum.sort()
    by_set = changes_by_set(decoded, decoded_idxs)

    for {relid, idxs} <- Enum.group_by(decoded_idxs, &elem(metas, &1).relid),
        class <- Map.get(layout.classes_by_relid, relid, []),
        candidates = if(class.set == nil, do: idxs, else: Map.get(by_set, class.set, [])),
        [_ | _] = passing <- [Enum.filter(candidates, &wanted?(class, elem(metas, &1).action))] do
      {deletes, rest} = Enum.split_with(passing, &(elem(metas, &1).action == "D"))
      {relid, rest, deletes, class}
    end
  end

  defp wanted?(%{deletes_only: true}, action) when action != "D", do: false
  defp wanted?(%{actions: actions}, action), do: action in actions

  defp changes_by_set(decoded, idxs) do
    for idx <- Enum.reverse(idxs), set <- Map.fetch!(decoded, idx).sets, reduce: %{} do
      acc -> Rows.prepend(acc, set, idx)
    end
  end

  # Per class: the changes every one of its groups gets, and those its groups' checks answer for.
  # A deleted row can't be checked, so its delete goes to every group, as in Postgres Changes v1.
  defp passing(classes, layout) do
    for {relid, rest, deletes, %{key: key}} <- classes do
      if Map.fetch!(layout.relations, relid).rls?,
        do: {key, deletes, rest},
        else: {key, rest ++ deletes, []}
    end
  end
end
