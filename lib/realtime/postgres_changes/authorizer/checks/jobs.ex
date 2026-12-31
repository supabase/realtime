defmodule Realtime.PostgresChanges.Authorizer.Checks.Jobs do
  @moduledoc """
  Builds a batch's RLS check jobs and the row sets they are asked about. A job is a list of checks
  asked about the same changes, as `{position of its row set, checks}`.
  """

  alias Realtime.PostgresChanges.Authorizer.Rows

  @typedoc "The changes checks are asked about, as JSON, and how many there are."
  @type row_set :: {String.t(), pos_integer()}

  # A list is cheaper than a set until it is long, and a check usually sees a change or two.
  @set_from 16

  @doc false
  def seen_set(idxs, n) when n < @set_from, do: idxs
  def seen_set(idxs, _n), do: MapSet.new(idxs)

  @doc false
  def seen?(idxs, idx) when is_list(idxs), do: idx in idxs
  def seen?(set, idx), do: MapSet.member?(set, idx)

  @doc false
  # Checks asking about the same changes share a row set, so it is encoded once, not once per user.
  def check_jobs(classes, change_of) do
    by_relid =
      classes
      |> asked()
      |> Enum.group_by(
        fn {{relid, _class_keys}, _asked} -> relid end,
        fn {_key, {checks, idxs}} -> {union(idxs), checks} end
      )
      |> Map.new(fn {relid, jobs} ->
        by_idxs = jobs |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.with_index()
        row_sets = for {{idxs, _jobs}, _position} <- by_idxs, do: row_set(idxs, change_of)
        jobs = for {{_idxs, jobs}, position} <- by_idxs, checks <- jobs, do: {position, checks}
        {relid, {row_sets, jobs}}
      end)

    {Map.new(by_relid, fn {relid, {row_sets, _jobs}} -> {relid, row_sets} end),
     Map.new(by_relid, fn {relid, {_row_sets, jobs}} -> {relid, jobs} end)}
  end

  # A job spanning several classes appears in each, so it collects the changes of all of them.
  defp asked(classes) do
    for {relid, [_ | _] = idxs, _deletes, class} <- classes, {class_keys, checks} <- class.jobs, reduce: %{} do
      acc -> Map.update(acc, {relid, class_keys}, {checks, [idxs]}, fn {checks, all} -> {checks, [idxs | all]} end)
    end
  end

  defp union([idxs]), do: idxs
  defp union(all), do: all |> Enum.concat() |> Enum.uniq() |> Enum.sort()

  defp row_set(idxs, change_of),
    do: {Jason.encode!(Enum.map(idxs, &%{i: &1, k: change_of.(&1).keys})), length(idxs)}

  @doc false
  # Checks whose groups span the same classes share one job, asked about the union of their changes.
  def class_jobs(classes, settings?) do
    members = for %{key: key, groups: groups} <- classes, {_gidx, group} <- groups, do: {group.check, key, group}
    class_keys = Enum.group_by(members, fn {check, _key, _group} -> check end, fn {_check, key, _group} -> key end)

    members
    |> Enum.uniq_by(fn {check, _key, _group} -> check end)
    |> Enum.group_by(
      fn {check, _key, _group} -> Enum.sort(Map.fetch!(class_keys, check)) end,
      fn {check, _key, group} -> {check, group.role, group.claims_json, if(settings?, do: group.sub)} end
    )
    |> Enum.reduce(%{}, fn {keys, _checks} = job, acc -> Enum.reduce(keys, acc, &Rows.prepend(&2, &1, job)) end)
  end
end
