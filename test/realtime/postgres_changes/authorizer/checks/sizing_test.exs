defmodule Realtime.PostgresChanges.Authorizer.Checks.SizingTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Authorizer.Checks.Sizing

  describe "chunk sizing" do
    @describetag pure: true

    test "one chunk per connection" do
      assert Sizing.chunk_size(1, 8) == 1
      assert Sizing.chunk_size(1_000, 8) == 125
      assert Sizing.chunk_size(50_000, 8) == 6_250
    end

    test "a call aims at a fifth of the statement timeout, counted per subscriber and change, 1,000 before any was measured" do
      assert Sizing.max_units_per_call(nil, 25_000) == 1_000
      assert Sizing.max_units_per_call(8_000, 25_000) == 625
      assert Sizing.max_units_per_call(64, 25_000) == 78_125
      assert Sizing.max_units_per_call(0, 25_000) == 5_000_000
      assert Sizing.max_units_per_call(8_000, 1_000) == 25
      assert Sizing.max_units_per_call(30_000_000, 25_000) == 1
    end

    # Each check with the changes it is asked about, over every call.
    defp asked(chunks) do
      for %{row_sets: row_sets, jobs: jobs} <- chunks,
          {s, entries} <- jobs,
          {json, _size} = Enum.at(row_sets, s),
          %{"i" => i} <- Jason.decode!(json),
          {check, _role, _claims, _sub} <- entries,
          do: {check, i}
    end

    defp row_set(idxs), do: {Jason.encode!(for(i <- idxs, do: %{i: i, k: %{id: i}})), Enum.count(idxs)}
    defp entries(checks), do: for(check <- checks, do: {check, "authenticated", "{}", nil})

    test "a check asked about more changes than a call may take is split by changes, and each call gets only its row sets" do
      rls_pool = %{concurrency: 2, statement_timeout: 25_000}
      row_sets = %{1 => [row_set(0..2_499), row_set(5_000..5_002)]}
      jobs = %{1 => [{0, entries([0, 1])}, {1, entries(2..4)}]}

      chunks = Sizing.check_chunks(rls_pool, row_sets, jobs)

      assert Enum.all?(chunks, &(&1.units <= 1_000))
      assert Enum.sum_by(chunks, & &1.units) == 5_009
      assert Enum.all?(chunks, &(length(&1.row_sets) == &1.jobs |> Enum.uniq_by(fn {s, _} -> s end) |> length()))

      assert Enum.sort(asked(chunks)) ==
               Enum.sort(for(c <- [0, 1], i <- 0..2_499, do: {c, i}) ++ for(c <- 2..4, i <- 5_000..5_002, do: {c, i}))
    end

    test "a call that timed out is split by what it cost at least, down to one unit" do
      rls_pool = %{concurrency: 1, statement_timeout: 25_000}
      [chunk] = Sizing.check_chunks(rls_pool, %{1 => [row_set(0..9)]}, %{1 => [{0, entries(0..99)}]})
      assert %{units: 1_000} = chunk

      Sizing.timed_out(1, 25_000, 1_000)
      smaller = Sizing.resize(chunk, rls_pool)
      assert Enum.map(smaller, & &1.units) == List.duplicate(200, 5)
      assert Enum.sort(Enum.flat_map(smaller, &asked([&1]))) == Enum.sort(asked([chunk]))

      Sizing.timed_out(1, 25_000, 1)
      assert length(Sizing.resize(chunk, rls_pool)) == 1_000
    end
  end
end
