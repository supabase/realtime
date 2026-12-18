defmodule Realtime.PostgresChanges.Authorizer.Delivery do
  @moduledoc "Runs a prepared plan's RLS checks, then emits the batch's rows."

  use Realtime.Logs

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.Authorizer
  alias Realtime.PostgresChanges.Authorizer.Checks
  alias Realtime.PostgresChanges.Authorizer.Checks.Call
  alias Realtime.PostgresChanges.Authorizer.Checks.Jobs
  alias Realtime.PostgresChanges.Authorizer.Rows

  @doc """
  Runs the plan's RLS checks and emits its rows in a task, with the node of each subscription id
  they may name. Waits for the `previous` batch's task before emitting, so no subscriber sees
  changes out of order. Returns the task still running, `previous` when there is nothing to emit.
  """
  @spec deliver(
          Authorizer.plan(),
          pos_integer(),
          (Postgrex.Result.t(), %{binary() => node()} -> term()),
          Task.t() | nil
        ) :: {:ok, Task.t() | nil}
  def deliver(%{passing: [], emission: %{errors: errors}}, _max_record_bytes, _emit, previous)
      when map_size(errors) == 0,
      do: {:ok, previous}

  def deliver(plan, max_record_bytes, emit, previous) do
    visible = Checks.run_checks(plan.rls_pool, plan.row_sets, plan.checks)
    await_emission(previous, plan.rls_pool.tenant_id)

    # Only what an emission reads: the task copies everything it is given.
    slice =
      plan
      |> Map.take([:metas, :relations, :decoded, :passing])
      |> Map.merge(plan.emission)
      |> Map.put(:visible, visible)

    {:ok,
     Task.Supervisor.async_nolink(Checks.task_supervisor(plan.rls_pool), fn ->
       case Rows.rows_for(slice, allowed(slice), max_record_bytes) do
         [] -> :ok
         rows -> emit.(Rows.result(rows), Rows.nodes(slice))
       end
     end)}
  end

  @doc "Waits for an emission task; one that takes longer than a check may is killed."
  @spec await_emission(Task.t() | nil, String.t() | nil) :: :ok
  def await_emission(nil, _tenant_id), do: :ok

  def await_emission(task, tenant_id) do
    case Task.yield(task, Call.check_timeout()) || Task.shutdown(task, :brutal_kill) do
      {:ok, _handled} -> :ok
      other -> emission_failed(tenant_id, other)
    end
  end

  @doc "Logs and counts an emission task that did not finish."
  @spec emission_failed(String.t() | nil, term()) :: :ok
  def emission_failed(tenant_id, reason) do
    log_error("RlsDeliverFailed", "a delivery task failed, its subscribers miss this batch: #{inspect(reason)}")
    PostgresChanges.undelivered(tenant_id, :delivery_failed)
  end

  # The groups allowed each change. A shared check was asked about every one of its groups'
  # changes, so each group takes only its own.
  defp allowed(slice) do
    for {class_key, unchecked, checked} <- slice.passing,
        gidx <- Map.fetch!(slice.class_gidxs, class_key),
        idxs <- [unchecked, seen(slice.visible, elem(slice.group_checks, gidx), checked)],
        idx <- idxs,
        reduce: %{} do
      acc -> Rows.prepend(acc, idx, gidx)
    end
  end

  defp seen(visible, check, idxs) do
    case visible do
      %{^check => seen} -> Enum.filter(idxs, &Jobs.seen?(seen, &1))
      %{} -> []
    end
  end
end
