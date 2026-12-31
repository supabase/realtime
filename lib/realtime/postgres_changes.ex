defmodule Realtime.PostgresChanges do
  @moduledoc """
  Postgres Changes v2: a CDC driver that reads the WAL through a temporary pgoutput slot and keeps
  subscriptions in Realtime. Enabled per tenant by the `postgres_changes_pgoutput` feature flag.
  """

  @behaviour Realtime.PostgresCdc
  use Realtime.Logs

  alias Realtime.GenCounter
  alias Realtime.GenRpc
  alias Realtime.PostgresChanges.FastlaneSender
  alias Realtime.PostgresChanges.Subscriptions

  @impl true
  @spec handle_connect(map()) :: {:ok, {pid(), pid(), :ets.tid()}} | {:error, String.t()} | nil
  def handle_connect(%{"id" => tenant} = args) do
    case :syn.lookup(scope(tenant), tenant) do
      {_pid, %{poller: {:error, message}}} ->
        {:error, message}

      {_pid, %{poller: :ready, manager: manager, subs_pool: conn, subscriptions_table: table}} when is_pid(manager) ->
        {:ok, {manager, conn, table}}

      {_pid, _starting} ->
        nil

      :undefined ->
        start_distributed(args)
        nil
    end
  end

  @impl true
  def handle_after_connect({manager, conn, table}, settings, params_list, tenant) do
    with {:ok, subscription_list} <- subscription_list(params_list) do
      pool_size = Map.get(settings, "subcriber_pool_size", 4)
      publication = settings["publication"]
      create_subscription(conn, table, tenant, publication, pool_size, subscription_list, manager, self())
    end
  end

  @doc """
  Validates and stores subscriptions on the node of `conn`. Database timeouts count against the error rate.

  Returns `{:error, :database_timeout}` on a timeout or once the error rate has tripped, and
  `{:error, :rate_counter_error}` when the rate can't be read.
  """
  @spec create_subscription(pid(), :ets.tid(), String.t(), String.t(), pos_integer(), list(), pid(), pid()) ::
          {:ok, [map()]} | {:error, :database_timeout | :rate_counter_error | term()} | {:error, :rpc_error, term()}
  def create_subscription(conn, table, tenant, publication, pool_size, subscription_list, manager, caller)
      when node(conn) == node() do
    with_rate_counter(tenant, pool_size, fn rate_counter ->
      case Subscriptions.create_in_memory(conn, publication, subscription_list, table, manager, caller) do
        {:error, reason} when is_exception(reason, DBConnection.ConnectionError) ->
          database_timeout(rate_counter)

        {:error, {kind, _}} when kind in [:exit, :database_timeout] ->
          database_timeout(rate_counter)

        response ->
          response
      end
    end)
  end

  def create_subscription(conn, table, tenant, publication, pool_size, subscription_list, manager, caller) do
    with_rate_counter(tenant, pool_size, fn rate_counter ->
      args = [conn, table, tenant, publication, pool_size, subscription_list, manager, caller]

      case GenRpc.call(node(conn), __MODULE__, :create_subscription, args, timeout: 15_000, tenant_id: tenant) do
        {:error, reason} = error when reason in [:database_timeout, :rate_counter_error] ->
          GenCounter.add(rate_counter.id)
          error

        response ->
          response
      end
    end)
  end

  defp database_timeout(rate_counter) do
    GenCounter.add(rate_counter.id)
    {:error, :database_timeout}
  end

  defp with_rate_counter(tenant, pool_size, fun) do
    case rate_counter(tenant, pool_size) do
      {:ok, %{limit: %{triggered: false}} = rate_counter} ->
        fun.(rate_counter)

      {:ok, _triggered} ->
        {:error, :database_timeout}

      {:error, reason} ->
        log_error("RateCounterError", reason)
        {:error, :rate_counter_error}
    end
  end

  defp rate_counter(tenant, pool_size) do
    tenant
    |> Realtime.Tenants.subscription_errors_per_second_rate(pool_size)
    |> Realtime.RateCounter.get()
  rescue
    e -> {:error, e}
  end

  defp subscription_list(params_list) do
    Enum.reduce_while(params_list, {:ok, []}, fn params, {:ok, acc} ->
      case Subscriptions.parse_subscription_params(params[:params]) do
        {:ok, subscription_params} ->
          {:cont, {:ok, [%{id: params.id, claims: params.claims, subscription_params: subscription_params} | acc]}}

        {:error, reason} ->
          {:halt, {:error, {:malformed_subscription_params, reason}}}
      end
    end)
  end

  @impl true
  def handle_subscribe(_pg_change_params, tenant, metadata) do
    FastlaneSender.subscribe(tenant, Keyword.fetch!(metadata, :metadata))
  end

  @impl true
  @doc "Stops the tenant's `PostgresChanges.WorkerSupervisor`; `reason` reaches its channels in the down event."
  @spec handle_stop(String.t(), non_neg_integer(), term()) :: :ok
  def handle_stop(tenant, timeout, reason \\ :shutdown) when is_binary(tenant) do
    case :syn.whereis_name({scope(tenant), tenant}) do
      :undefined -> :ok
      pid -> Supervisor.stop(pid, reason, timeout)
    end
  end

  @doc "Stop reason that makes v2 channels resubscribe with the tenant's current driver."
  @spec driver_changed_reason() :: {:shutdown, :driver_changed}
  def driver_changed_reason, do: {:shutdown, :driver_changed}

  @doc false
  def start_distributed(%{"region" => region, "id" => tenant} = args) do
    platform_region = Realtime.Nodes.platform_region_translator(region)
    launch_node = Realtime.Nodes.launch_node(platform_region, node(), tenant)

    Logger.info("Starting Postgres Changes v2 on #{inspect(launch_node)} for region #{inspect(region)}")

    case GenRpc.call(launch_node, __MODULE__, :start, [args], timeout: 30_000, tenant_id: tenant) do
      {:ok, _pid} = ok ->
        ok

      {:error, {:already_started, _pid}} = error ->
        error

      error ->
        log_error("ErrorStartingPostgresCDC", error)
        error
    end
  end

  @doc "Starts the tenant's `PostgresChanges.WorkerSupervisor` on this node."
  @spec start(map()) :: DynamicSupervisor.on_start_child()
  def start(%{"id" => tenant} = args) when is_binary(tenant) do
    DynamicSupervisor.start_child(
      {:via, PartitionSupervisor, {__MODULE__.DynamicSupervisor, tenant}},
      %{id: tenant, start: {__MODULE__.WorkerSupervisor, :start_link, [args]}, restart: :temporary}
    )
  end

  @doc "The `:syn` name and initial meta of the tenant's `PostgresChanges.WorkerSupervisor`."
  @spec supervisor_id(String.t(), String.t() | nil) :: {atom(), String.t(), map()}
  def supervisor_id(tenant, region) do
    meta = %{region: region, manager: nil, subs_pool: nil, subscriptions_table: nil, poller: nil}
    {scope(tenant), tenant, meta}
  end

  @doc "Merges `changes` into the supervisor's `:syn` meta; only allowed from the supervisor's node."
  @spec update_meta(String.t(), map()) :: {:ok, {pid(), map()}} | {:error, term()}
  def update_meta(tenant, changes) do
    :syn.update_registry(scope(tenant), tenant, fn pid, meta ->
      if node(pid) == node() do
        Map.merge(meta, changes)
      else
        Logger.warning("Node mismatch for tenant #{tenant} #{inspect(node(pid))} #{inspect(node())}")
        meta
      end
    end)
  end

  @doc "The `:syn` scope holding the tenant's `PostgresChanges.WorkerSupervisor`."
  @spec scope(String.t()) :: atom()
  def scope(tenant) do
    shards = Application.fetch_env!(:realtime, :postgres_cdc_scope_shards)
    scope_name(:erlang.phash2(tenant, shards))
  end

  @doc """
  Emits an undelivered-changes telemetry event. Reads tenant metadata from the cache only, since
  it runs on the delivery path and must not hit the database.
  """
  @spec undelivered(String.t() | nil, atom(), pos_integer()) :: :ok
  def undelivered(tenant_id, reason, count \\ 1) do
    metadata =
      case is_binary(tenant_id) && Realtime.Tenants.Cache.cached_tenant_by_external_id(tenant_id) do
        %Realtime.Api.Tenant{} = tenant -> Realtime.Telemetry.tenant_metadata(tenant)
        _ -> Realtime.Telemetry.tenant_metadata(tenant_id, nil)
      end

    :telemetry.execute(
      [:realtime, :postgres_changes, :undelivered],
      %{count: count},
      Map.put(metadata, :reason, reason)
    )
  end

  @doc "Every scope `scope/1` returns."
  @spec scopes() :: [atom()]
  def scopes do
    shards = Application.fetch_env!(:realtime, :postgres_cdc_scope_shards)
    Enum.map(0..(shards - 1), &scope_name/1)
  end

  defp scope_name(shard), do: :"#{Realtime.Syn.PostgresCdc.syn_topic_prefix()}v2_#{shard}"
end
