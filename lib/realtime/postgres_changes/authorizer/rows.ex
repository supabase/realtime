defmodule Realtime.PostgresChanges.Authorizer.Rows do
  @moduledoc "Builds `realtime.apply_rls`-shaped rows, one per change and (role, selected columns), in slot order."

  alias Realtime.PostgresChanges.Authorizer.Relations

  @columns ~w(type schema table columns record old_record commit_timestamp subscription_ids errors)

  @type result :: %Postgrex.Result{}

  @actions %{"I" => "INSERT", "U" => "UPDATE", "D" => "DELETE"}
  @kinds %{"I" => :insert, "U" => :update, "D" => :delete}

  @doc false
  def result(rows), do: %Postgrex.Result{columns: @columns, rows: rows, num_rows: length(rows)}

  @doc false
  def rows_for(slice, allowed, max_record_bytes) do
    {rows, _cache} =
      slice.metas
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.flat_map_reduce(%{}, fn {meta, idx}, cache ->
        if is_map_key(slice.relations, meta.relid),
          do: rows(meta, idx, Map.get(allowed, idx, []), slice, max_record_bytes, cache),
          else: {[], cache}
      end)

    rows
  end

  @doc false
  def shape(relation, role, selected) do
    columns =
      Enum.filter(relation.columns, fn column ->
        MapSet.member?(column.roles, role) and (selected == nil or column.pk? or column.name in selected)
      end)

    error = Relations.pk_error(relation, role)
    shown = Map.new(columns, &{&1.name, Jason.encode!(&1.name)})

    %{
      error: error,
      columns: Jason.encode!(Enum.map(columns, &%{name: &1.name, type: &1.type})),
      shown: shown,
      shown_keys: Map.take(shown, Relations.pk_names(relation)),
      # No policy can be asked about a row that is gone, so its delete goes to everyone with only its key.
      full_old?: not relation.rls?
    }
  end

  @doc false
  def prepend(map, key, value), do: Map.update(map, key, [value], &[value | &1])

  defp rows(meta, idx, gidxs, slice, max_record_bytes, cache) do
    kind = Map.fetch!(@kinds, meta.action)

    acc =
      if meta.action == "D",
        do: {%{}, cache},
        else: add_ids({:errors, meta.relid}, kind, slice, {%{}, cache})

    {by_shape, cache} = Enum.reduce(gidxs, acc, &add_ids(&1, kind, slice, &2))

    if map_size(by_shape) == 0 do
      {[], cache}
    else
      shapes = Map.fetch!(slice.shapes, meta.relid)
      change = change(meta, Map.get(slice.decoded, idx), max_record_bytes)

      rows =
        for {s, ids} <- by_shape |> Map.to_list() |> List.keysort(0),
            do: row(change, elem(shapes, s), in_order(ids))

      {rows, cache}
    end
  end

  @doc "The node of each subscription id a slice can emit to."
  def nodes(%{members: members, errors: errors}) do
    for subs <- Tuple.to_list(members) ++ Map.values(errors), {id, _kind, _s, node} <- subs, into: %{}, do: {id, node}
  end

  @doc false
  def selected_key(nil), do: ""
  def selected_key(columns), do: Enum.join(columns, ",")

  defp subscribers({:errors, relid}, slice), do: Map.get(slice.errors, relid, [])
  defp subscribers(gidx, %{members: members}), do: elem(members, gidx)

  defp add_ids(key, kind, slice, {by_shape, cache}) do
    case subscribers(key, slice) do
      [] ->
        {by_shape, cache}

      [{id, sub_kind, s, _node}] when sub_kind == :all or sub_kind == kind ->
        {prepend(by_shape, s, id), cache}

      [_sub] ->
        {by_shape, cache}

      subs ->
        {ids, cache} =
          case cache do
            %{{^key, ^kind} => ids} ->
              {ids, cache}

            %{} ->
              ids = shape_ids(subs, kind)
              {ids, Map.put(cache, {key, kind}, ids)}
          end

        {Enum.reduce(ids, by_shape, fn {s, ids}, acc -> prepend(acc, s, ids) end), cache}
    end
  end

  defp shape_ids(subs, kind) do
    subs
    |> Enum.reduce(%{}, fn
      {id, sub_kind, s, _node}, acc when sub_kind == :all or sub_kind == kind -> prepend(acc, s, id)
      _sub, acc -> acc
    end)
    |> Enum.map(fn {s, ids} -> {s, :lists.reverse(ids)} end)
  end

  defp in_order(newest_first) do
    Enum.reduce(newest_first, [], fn
      ids, tail when is_list(ids) -> ids ++ tail
      id, tail -> [id | tail]
    end)
  end

  defp change(meta, change, max_record_bytes) do
    %{
      meta: meta,
      type: Map.fetch!(@actions, meta.action),
      record: record(meta.action, change),
      old: if(change, do: change.old, else: []),
      too_big?: meta.bytes > max_record_bytes,
      commit_timestamp: commit_timestamp(meta.commit_us)
    }
  end

  defp record(action, %{new: _new} = change) when action in ["I", "U"], do: new_row(change)

  defp record(_action, _change), do: []

  defp row(%{meta: %{action: action} = meta} = change, %{error: error}, ids)
       when is_binary(error) and action != "D",
       do: [change.type, meta.schema, meta.table, "[]", "{}", "{}", nil, ids, [error]]

  defp row(%{meta: meta, too_big?: too_big?} = change, shape, ids) do
    shown = shape.shown

    record =
      case meta.action do
        "D" -> "{}"
        _ -> object(change.record, shown, too_big?)
      end

    old_record =
      case meta.action do
        "U" -> object(change.old, shown, too_big?)
        "D" when shape.full_old? -> object(change.old, shown, too_big?)
        "D" -> object(change.old, shape.shown_keys, too_big?)
        "I" -> "{}"
      end

    [
      change.type,
      meta.schema,
      meta.table,
      shape.columns,
      record,
      old_record,
      change.commit_timestamp,
      ids,
      if(too_big?, do: ["Error 413: Payload Too Large"], else: [])
    ]
  end

  # Matches apply_rls: oversized records keep only values up to 64 bytes, and never NULLs.
  defp fits?(nil), do: false
  defp fits?(value), do: byte_size(value) <= 64

  defp object(pairs, shown, too_big?) do
    case for {name, value} <- pairs,
             encoded = Map.get(shown, name),
             encoded != nil and (not too_big? or fits?(value)),
             do: [encoded, ?:, value || "null"] do
      [] -> "{}"
      fields -> IO.iodata_to_binary([?{, Enum.intersperse(fields, ?,), ?}])
    end
  end

  @doc false
  # Unchanged TOAST values are missing from the new row, so they come from the old row when present.
  def new_row(%{new: new, old: old}) do
    new_names = Map.new(new, &{elem(&1, 0), true})
    new ++ Enum.reject(old, &is_map_key(new_names, elem(&1, 0)))
  end

  defp commit_timestamp(commit_us) do
    commit_us |> DateTime.from_unix!(:microsecond) |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
  end
end
