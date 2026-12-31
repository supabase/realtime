defmodule Realtime.PostgresChanges.Authorizer.Checks.Sizing do
  @moduledoc "Splits a batch's RLS checks into calls sized by what each relation's policies cost."

  use Realtime.Logs

  @slow_unit_us 1_000
  @slow_check_log_ms 60_000
  # A unit is one subscriber's check of one change.
  @first_units_per_call 1_000

  @typedoc "One call: `jobs` ask about `row_sets` by position, `n` checks of `units` in all."
  @type chunk :: %{
          relid: non_neg_integer(),
          row_sets: [Realtime.PostgresChanges.Authorizer.Checks.Jobs.row_set()],
          jobs: [{non_neg_integer(), [tuple()]}],
          n: pos_integer(),
          units: pos_integer(),
          retried?: boolean()
        }

  @doc false
  def check_chunks(rls_pool, row_sets, checks) do
    whole =
      for {relid, jobs} <- checks do
        row_sets = Map.fetch!(row_sets, relid)
        %{relid: relid, row_sets: row_sets, jobs: jobs, n: nil, units: units(jobs, row_sets), retried?: false}
      end

    per_connection = whole |> Enum.sum_by(& &1.units) |> chunk_size(rls_pool.concurrency)
    Enum.flat_map(whole, &split(&1, max_units(&1.relid, rls_pool), per_connection))
  end

  @doc false
  def resize(%{units: units} = chunk, rls_pool) do
    max_units = max_units(chunk.relid, rls_pool)
    if units > max_units, do: split(chunk, max_units, max_units), else: [chunk]
  end

  defp units(jobs, row_sets) do
    sizes = sizes(row_sets)
    Enum.sum_by(jobs, fn {s, entries} -> length(entries) * elem(sizes, s) end)
  end

  defp sizes(row_sets), do: row_sets |> Enum.map(&elem(&1, 1)) |> List.to_tuple()

  # No call passes `max_units`, while `per_connection` only spreads whole checks over the pool.
  defp split(chunk, max_units, per_connection) do
    {row_sets, jobs} = split_rows(chunk.row_sets, chunk.jobs, max_units)
    sizes = sizes(row_sets)
    row_sets = List.to_tuple(row_sets)

    for {jobs, n, units} <- chunk_jobs(jobs, sizes, min(max_units, per_connection)) do
      {row_sets, jobs} = own_row_sets(row_sets, jobs)
      %{chunk | row_sets: row_sets, jobs: jobs, n: n, units: units}
    end
  end

  defp split_rows(row_sets, jobs, max_rows) do
    if Enum.all?(row_sets, fn {_json, size} -> size <= max_rows end) do
      {row_sets, jobs}
    else
      {parts, _next} =
        Enum.map_reduce(row_sets, 0, fn row_set, next ->
          parts = row_set_parts(row_set, max_rows)
          {Enum.with_index(parts, next), next + length(parts)}
        end)

      by_set = List.to_tuple(parts)
      jobs = for {s, entries} <- jobs, {_part, part} <- elem(by_set, s), do: {part, entries}
      {parts |> Enum.concat() |> Enum.map(&elem(&1, 0)), jobs}
    end
  end

  defp row_set_parts({_json, size} = row_set, max_rows) when size <= max_rows, do: [row_set]

  defp row_set_parts({json, _size}, max_rows) do
    for rows <- json |> Jason.decode!() |> Enum.chunk_every(max_rows), do: {Jason.encode!(rows), length(rows)}
  end

  # A call is sent only the row sets it asks about.
  defp own_row_sets(row_sets, jobs) do
    used = jobs |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    position = used |> Enum.with_index() |> Map.new()
    {Enum.map(used, &elem(row_sets, &1)), for({s, entries} <- jobs, do: {Map.fetch!(position, s), entries})}
  end

  # A call is a list of jobs, so a job that fits whole goes in without copying its entries.
  defp chunk_jobs(jobs, sizes, budget) do
    {call, n, units, chunks} =
      Enum.reduce(jobs, {[], 0, 0, []}, fn {s, entries}, acc ->
        chunk(s, entries, length(entries), elem(sizes, s), budget, acc)
      end)

    if n == 0, do: chunks, else: [{call, n, units} | chunks]
  end

  defp chunk(s, entries, left, rows, budget, {call, n, units, chunks}) when n > 0 and units + rows > budget,
    do: chunk(s, entries, left, rows, budget, {[], 0, 0, [{call, n, units} | chunks]})

  defp chunk(s, entries, left, rows, budget, {call, n, units, chunks}) do
    case max(div(budget - units, rows), 1) do
      fit when fit >= left ->
        {[{s, entries} | call], n + left, units + left * rows, chunks}

      fit ->
        {now, later} = :lists.split(fit, entries)
        chunk(s, later, left - fit, rows, budget, {[{s, now} | call], n + fit, units + fit * rows, chunks})
    end
  end

  @doc false
  # One chunk per connection: one round trip rather than one per wave.
  def chunk_size(total, concurrency), do: total |> Kernel.+(concurrency - 1) |> div(concurrency) |> max(1)

  defp max_units(relid, rls_pool),
    do: max_units_per_call(Process.get({__MODULE__, :unit_us, relid}), rls_pool.statement_timeout)

  @doc false
  # Calls aim at a fifth of the statement timeout, so expensive policies still finish in time.
  def max_units_per_call(nil, _timeout_ms), do: @first_units_per_call
  def max_units_per_call(us_per_unit, timeout_ms), do: max(div(timeout_ms * 200, max(us_per_unit, 1)), 1)

  @doc false
  def measured(relid, us, n, units) do
    report_slow_policy(relid, us, n, units)
    sample = div(us, max(units, 1))

    average =
      case Process.get({__MODULE__, :unit_us, relid}) do
        nil -> sample
        previous -> div(previous * 3 + sample, 4)
      end

    Process.put({__MODULE__, :unit_us, relid}, average)
  end

  @doc false
  # A call that timed out cost at least its timeout.
  def timed_out(relid, timeout_ms, units) do
    known = Process.get({__MODULE__, :unit_us, relid}, 0)
    Process.put({__MODULE__, :unit_us, relid}, max(known, div(timeout_ms * 1_000, units)))
  end

  defp report_slow_policy(relid, us, n, units) when div(us, max(units, 1)) >= @slow_unit_us do
    now = System.monotonic_time(:millisecond)
    key = {__MODULE__, :slow_policy, relid}

    last = Process.get(key)

    if last == nil or now - last >= @slow_check_log_ms do
      Process.put(key, now)

      log_warning(
        "RlsPolicySlow",
        "RLS checks on relation #{relid} take #{Float.round(us / max(units, 1) / 1000, 1)}ms per subscriber " <>
          "and change (#{n} subscribers and #{units} checks of a change in one call). Postgres Changes " <>
          "checks every change once per subscriber: index the columns the table's SELECT policies read, " <>
          "and wrap auth functions in (select ...)."
      )
    end
  end

  defp report_slow_policy(_relid, _us, _n, _units), do: :ok
end
