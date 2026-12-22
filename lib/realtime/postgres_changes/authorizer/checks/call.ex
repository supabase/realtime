defmodule Realtime.PostgresChanges.Authorizer.Checks.Call do
  @moduledoc "Runs one call of RLS checks in Postgres and reads which changes each check sees."

  alias Realtime.PostgresChanges.Authorizer
  alias Realtime.PostgresChanges.Authorizer.Checks.Jobs
  alias Realtime.PostgresChanges.Authorizer.Checks.Sizing

  @check_timeout 30_000
  # Postgres cancels a call this long before Postgrex would give up and close the connection.
  @cancel_margin 5_000
  @statement_timeout @check_timeout - @cancel_margin

  # One row of int arrays decodes far cheaper than a row per check. The time is measured in
  # Postgres so network or pool waits don't count as a slow policy.
  @check_sql "SELECT coalesce(array_agg(r.check_idx ORDER BY r.check_idx, v), '{}'), " <>
               "coalesce(array_agg(v ORDER BY r.check_idx, v), '{}'), " <>
               "(extract(epoch from clock_timestamp() - statement_timestamp()) * 1000000)::int8 " <>
               "FROM realtime.check_rls_batch($1::oid, $2::text[], $3::int[], $4::text[], $5::text[], $6::int[], $7::text[]) r, " <>
               "unnest(r.visible) v"

  @doc false
  def check_timeout, do: @check_timeout

  @doc false
  def statement_timeout, do: @statement_timeout

  @doc """
  Runs `chunk` on the pool, which must be local. Returns what the call cost, the changes each check
  sees and a message for each check that failed.
  """
  @spec run_chunk(Authorizer.rls_pool(), Sizing.chunk()) ::
          {:ok, non_neg_integer(), %{optional(integer()) => [non_neg_integer()] | MapSet.t()}, [String.t()]}
          | {:error, Exception.t()}
  def run_chunk(rls_pool, %{relid: relid, row_sets: row_sets, jobs: jobs}) do
    {checks, roles, claims, sets, subs} = call_params(jobs)
    params = [relid, Enum.map(row_sets, &elem(&1, 0)), checks, roles, claims, sets, subs]

    case :timer.tc(fn -> query_checks(rls_pool, params) end) do
      {us, {:ok, %Postgrex.Result{rows: [[checks, idxs, db_us]], messages: messages}}} ->
        {:ok, min(db_us, us), visible(checks, idxs, []), failed(messages)}

      {_us, {:error, error}} ->
        {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  # Postgres fixes a statement's timeout when it starts, so only SET LOCAL in a prior statement of
  # the transaction reaches it, not set_config in the same statement or SET on the function.
  defp query_checks(%{pool: conn, statement_timeout: ms}, params) do
    Postgrex.transaction(
      conn,
      fn tx ->
        opts = [cache_statement: "realtime_check_rls_batch", timeout: @check_timeout]

        with {:ok, _} <- Postgrex.query(tx, "SET LOCAL statement_timeout = #{ms}", []),
             {:ok, result} <- Postgrex.query(tx, @check_sql, params, opts) do
          result
        else
          {:error, error} -> Postgrex.rollback(tx, error)
        end
      end,
      timeout: @check_timeout
    )
  end

  # Failed checks come back as warnings; their subscribers get nothing (fail closed).
  defp failed(messages) do
    for %{message: "realtime.check_rls_batch: check on " <> _ = message} <- messages, do: message
  end

  # A cached RLS plan depends on the role, so each role change between checks replans the policy.
  # A relation's policies read the claim settings for every check or for none.
  defp call_params([{_s, [{_check, role, _claims, sub} | _]} | _] = jobs) do
    entries = for {s, entries} <- jobs, {c, r, cl, su} <- entries, do: {c, r, cl, s, su}
    entries = if Enum.all?(entries, &(elem(&1, 1) == role)), do: entries, else: List.keysort(entries, 1)

    {checks, roles, claims, sets, subs} =
      List.foldr(entries, {[], [], [], [], []}, fn {c, r, cl, s, su}, {cs, rs, cls, ss, sus} ->
        {[c | cs], [r | rs], [cl | cls], [s | ss], [su | sus]}
      end)

    {checks, roles, claims, sets, if(sub != nil, do: subs)}
  end

  defp visible([], [], acc), do: :maps.from_list(acc)
  defp visible([check | checks], [idx | idxs], acc), do: visible(check, checks, idxs, [idx], 1, acc)

  defp visible(check, [check | checks], [idx | idxs], seen, n, acc),
    do: visible(check, checks, idxs, [idx | seen], n + 1, acc)

  defp visible(check, checks, idxs, seen, n, acc), do: visible(checks, idxs, [{check, Jobs.seen_set(seen, n)} | acc])
end
