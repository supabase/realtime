defmodule Realtime.PostgresChanges.Emitter do
  @moduledoc """
  Sends authorized rows to their subscribers: on this node through `PostgresChanges.FastlaneSender`,
  on the others through the tenant's remote sender.
  """

  alias Realtime.Adapters.Changes.DeletedRecord
  alias Realtime.Adapters.Changes.NewRecord
  alias Realtime.Adapters.Changes.UpdatedRecord
  alias Realtime.PostgresChanges.FastlaneSender
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias RealtimeWeb.TenantBroadcaster

  @expected_columns ~w(type schema table columns record old_record commit_timestamp subscription_ids errors)

  @doc """
  Emits `realtime.apply_rls`-shaped rows, with the node of each subscription id they name, and
  counts them against the tenant's rate. Returns how many rows there were.
  """
  @spec emit_rows(Postgrex.Result.t(), %{binary() => node()}, map(), RateCounter.Args.t(), pid()) :: non_neg_integer()
  def emit_rows(
        %Postgrex.Result{columns: @expected_columns, rows: rows},
        nodes,
        %{tenant: tenant_id} = tenant_metadata,
        rate_counter_args,
        remote
      ) do
    ensure_rate_counter(tenant_id, rate_counter_args)
    other_nodes = Node.list()

    for row <- rows do
      %{type: type, subscription_ids: ids} = change = record(row)
      Realtime.GenCounter.add(rate_counter_args.id, length(ids))
      payload = Jason.encode!(change)

      # A disconnected node's subscribers wait out the manager's grace period without deliveries.
      for {node, ids} <- by_node(ids, nodes, other_nodes), node == node() or node in other_nodes do
        if node == node(),
          do: deliver_local(tenant_metadata, type, payload, ids),
          else: FastlaneSender.deliver_remote(remote, node, type, payload, ids)
      end
    end

    length(rows)
  end

  defp by_node(ids, _nodes, []), do: [{node(), ids}]
  defp by_node(ids, nodes, _other_nodes), do: Enum.group_by(ids, &Map.fetch!(nodes, &1))

  # Payload size is sampled once per node, as Postgres Changes v1 does.
  defp deliver_local(%{tenant: tenant_id} = tenant_metadata, type, payload, ids) do
    TenantBroadcaster.collect_payload_size(tenant_metadata, {type, payload, ids}, :postgres_changes)
    FastlaneSender.deliver(tenant_id, type, payload, ids)
  end

  # A limit change stops the RateCounter and the worker restarts it, so build fresh args from the
  # cached tenant: the limit in the args from init may be stale.
  defp ensure_rate_counter(tenant_id, %RateCounter.Args{id: id} = rate_counter_args) do
    with {:error, :not_found} <- RateCounter.find(id) do
      case Tenants.Cache.get_tenant_by_external_id(tenant_id) do
        %Realtime.Api.Tenant{} = tenant -> tenant |> Tenants.db_events_per_second_rate() |> RateCounter.get()
        nil -> RateCounter.get(rate_counter_args)
      end
    end
  end

  defp record([type, schema, table, columns, record, old_record, commit_timestamp, ids, errors]) do
    change =
      case type do
        "INSERT" -> %NewRecord{record: Jason.Fragment.new(record)}
        "UPDATE" -> %UpdatedRecord{record: Jason.Fragment.new(record), old_record: Jason.Fragment.new(old_record)}
        "DELETE" -> %DeletedRecord{old_record: Jason.Fragment.new(old_record)}
      end

    %{
      change
      | columns: Jason.Fragment.new(columns),
        commit_timestamp: commit_timestamp,
        errors: if(errors in [nil, []], do: nil, else: errors),
        schema: schema,
        table: table,
        type: type,
        subscription_ids: ids
    }
  end
end
