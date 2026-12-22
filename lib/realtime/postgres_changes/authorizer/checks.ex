defmodule Realtime.PostgresChanges.Authorizer.Checks do
  @moduledoc """
  Runs a batch's RLS checks, one per (relation, claims), `concurrency` calls at a time. A check
  that fails, fails closed for its own claims only.
  """

  use Realtime.Logs

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.Authorizer
  alias Realtime.PostgresChanges.Authorizer.Checks.Call
  alias Realtime.PostgresChanges.Authorizer.Checks.Jobs
  alias Realtime.PostgresChanges.Authorizer.Checks.Sizing

  @connection_lost [:admin_shutdown, :crash_shutdown, :cannot_connect_now]

  @doc false
  # Partitioned per tenant so a busy tenant doesn't queue its spawns behind every other tenant's.
  def task_supervisor(%{tenant_id: tenant_id}),
    do: {:via, PartitionSupervisor, {Realtime.PostgresChanges.TaskSupervisors, tenant_id}}

  @doc "Checks on `pool`, `concurrency` calls at a time, each under a `statement_timeout`."
  @spec pool(pid(), pos_integer(), String.t()) :: Authorizer.rls_pool()
  def pool(pool, concurrency, tenant_id),
    do: %{pool: pool, concurrency: concurrency, tenant_id: tenant_id, statement_timeout: Call.statement_timeout()}

  @doc "The changes each check sees, by check id."
  @spec run_checks(Authorizer.rls_pool(), %{non_neg_integer() => [Jobs.row_set()]}, %{non_neg_integer() => list()}) ::
          %{optional(integer()) => [non_neg_integer()] | MapSet.t()}
  def run_checks(rls_pool, row_sets, checks),
    do: run_chunks(rls_pool, Sizing.check_chunks(rls_pool, row_sets, checks), %{}, %{})

  defp run_chunks(rls_pool, chunks, running, acc) do
    case spawn_chunks(rls_pool, chunks, running) do
      {_chunks, running} when map_size(running) == 0 ->
        acc

      {chunks, running} ->
        receive do
          {ref, result} when is_map_key(running, ref) ->
            Process.demonitor(ref, [:flush])
            {chunk, running} = Map.pop!(running, ref)
            {retry, visible} = checked(result, chunk, rls_pool)
            run_chunks(rls_pool, retry ++ chunks, running, Map.merge(acc, visible, &seen_by_both/3))

          {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
            {chunk, running} = Map.pop!(running, ref)
            check_failed(rls_pool, chunk.n, inspect(reason))
            run_chunks(rls_pool, chunks, running, acc)
        end
    end
  end

  # A check asked about more changes than a call may take answers in parts.
  defp seen_by_both(_check, one, other), do: Enum.into(other, MapSet.new(one))

  defp checked({:ok, us, visible, failed}, chunk, rls_pool) do
    Sizing.measured(chunk.relid, us, chunk.n, chunk.units)
    if failed != [], do: check_failed(rls_pool, length(failed), hd(failed))
    {[], visible}
  end

  defp checked({:error, {:remote, reason}}, chunk, %{pool: pool, tenant_id: tenant_id}) do
    log_error("RlsRemoteCheckFailed", "#{chunk.n} checks on #{node(pool)} failed, they get nothing: #{inspect(reason)}")
    PostgresChanges.undelivered(tenant_id, :remote_check_failed)
    {[], %{}}
  end

  # Checks only read, so a call can run again: once, so a batch takes at most twice its calls' timeouts.
  defp checked({:error, reason}, chunk, rls_pool) do
    timed_out? = match?(%Postgrex.Error{postgres: %{code: :query_canceled}}, reason)
    if timed_out?, do: Sizing.timed_out(chunk.relid, rls_pool.statement_timeout, chunk.units)

    if not chunk.retried? and ((timed_out? and chunk.units > 1) or connection_lost?(reason)) do
      {[%{chunk | retried?: true}], %{}}
    else
      check_failed(rls_pool, chunk.n, Exception.message(reason))
      {[], %{}}
    end
  end

  defp connection_lost?(%DBConnection.ConnectionError{}), do: true
  defp connection_lost?(%Postgrex.Error{postgres: %{code: code}}), do: code in @connection_lost
  defp connection_lost?(_error), do: false

  defp check_failed(rls_pool, n, reason) do
    log_error("RlsCheckFailed", "#{n} checks get nothing from this batch: #{reason}")
    PostgresChanges.undelivered(rls_pool.tenant_id, :rls_check_failed)
  end

  # Sized again before it runs: calls that finished since may have shown the policy to be slower.
  defp spawn_chunks(%{concurrency: concurrency} = rls_pool, [chunk | chunks], running)
       when map_size(running) < concurrency do
    [chunk | rest] = Sizing.resize(chunk, rls_pool)
    metadata = Logger.metadata()

    task =
      Task.Supervisor.async_nolink(task_supervisor(rls_pool), fn ->
        Logger.metadata(metadata)
        call(rls_pool, chunk)
      end)

    spawn_chunks(rls_pool, rest ++ chunks, Map.put(running, task.ref, chunk))
  end

  defp spawn_chunks(_rls_pool, chunks, running), do: {chunks, running}

  defp call(%{pool: pool} = rls_pool, chunk) when node(pool) == node(), do: Call.run_chunk(rls_pool, chunk)

  defp call(%{pool: pool, tenant_id: tenant_id} = rls_pool, chunk) do
    opts = [tenant_id: tenant_id, key: tenant_id, timeout: Call.check_timeout()]

    case Realtime.GenRpc.call(node(pool), Call, :run_chunk, [rls_pool, chunk], opts) do
      {:error, :rpc_error, reason} -> {:error, {:remote, reason}}
      result -> result
    end
  end
end
