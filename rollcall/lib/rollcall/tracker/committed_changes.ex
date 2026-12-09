defmodule Rollcall.Tracker.CommittedChanges do
  @moduledoc """
  The changes that the view committed, with the entries that left.

  `Rollcall.Tracker.Changes` names a leave by its id. `Rollcall.Tracker.View.write/2`
  deletes the entry of each leave and returns the entries in `leaves`, with
  their key and meta. The view no longer holds them after the write, so the
  tracker publishes from this struct.

  `joins` and `leaves` are both `Rollcall.partitioned_entry()`s.
  """

  @enforce_keys [:joins, :leaves]
  defstruct [:joins, :leaves]

  @type t :: %__MODULE__{
          joins: [Rollcall.partitioned_entry()],
          leaves: [Rollcall.partitioned_entry()]
        }

  def size(%__MODULE{joins: joins, leaves: leaves}), do: length(joins) + length(leaves)

  @doc """
  Returns a map from each partition that has a join or a leave to its diff.

  A diff is `{joins, leaves}`. Each side is a list of `{ref, key, meta}`
  tuples. The order of the entries in a diff is not defined. Changes with no
  join and no leave return `%{}`, so the tracker never publishes an empty diff.
  """
  @spec partition_diffs(t()) :: %{Rollcall.partition() => Rollcall.partition_diff()}
  def partition_diffs(%__MODULE__{joins: joins, leaves: leaves}) do
    join_diff =
      Enum.reduce(joins, %{}, fn {partition, ref, key, meta}, acc ->
        diff_entry = {ref, key, meta}

        Map.update(acc, partition, {[diff_entry], []}, fn {joins, leaves} ->
          {[diff_entry | joins], leaves}
        end)
      end)

    Enum.reduce(leaves, join_diff, fn {partition, ref, key, meta}, acc ->
      diff_entry = {ref, key, meta}

      Map.update(acc, partition, {[], [diff_entry]}, fn {joins, leaves} ->
        {joins, [diff_entry | leaves]}
      end)
    end)
  end

  @doc """
  Merges `later` into `earlier`, as one set of changes.

  A change in `later` replaces the change of the same ref in `earlier`:

    * A leave in `later` drops the join of its ref from `earlier`, and the
      result keeps the leave. A client that got the join in an earlier diff
      needs the leave. A client that did not get the join has no entry for the
      leave to remove, so the leave does nothing.
    * A join in `later` drops the leave of its ref from `earlier`, and the
      result keeps the join. A ref of a peer joins again when the peer comes
      back after a purge. A client applies the joins of a diff before its
      leaves, so a diff with the join and the leave of one ref removes the
      entry.

  `earlier` is `nil` when nothing is held, and the result is `later`.
  """
  @spec merge(t() | nil, t()) :: t()
  def merge(nil, later), do: later

  def merge(%__MODULE__{} = earlier, %__MODULE__{} = later) do
    %__MODULE__{
      joins: reject_refs(earlier.joins, later.leaves) ++ later.joins,
      leaves: reject_refs(earlier.leaves, later.joins) ++ later.leaves
    }
  end

  # Drops each entry of `entries` that has the partition and the ref of an entry in `by`.
  defp reject_refs(entries, by) do
    refs = MapSet.new(by, fn {partition, ref, _key, _meta} -> {partition, ref} end)
    Enum.reject(entries, fn {partition, ref, _key, _meta} -> {partition, ref} in refs end)
  end
end
