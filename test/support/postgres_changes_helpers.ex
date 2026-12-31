defmodule PostgresChangesHelpers do
  @moduledoc """
  Helpers for the Postgres Changes v2 tests that run the tenant's real tree.
  """

  import ExUnit.Assertions
  use TestHelpers

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.BatchWorker
  alias Realtime.PostgresChanges.SubscriptionManager

  @doc """
  Turns `flag` on or off for the tenant only: the flag itself exists and stays off for every other
  tenant.
  """
  def set_flag(flag, tenant_id, enabled) do
    {:ok, created} = Realtime.Api.upsert_feature_flag(%{name: flag, enabled: false})
    Realtime.FeatureFlags.Cache.update_cache(created)

    {:ok, tenant} = Realtime.FeatureFlags.set_tenant_flag(flag, tenant_id, enabled)
    Realtime.Tenants.Cache.update_cache(tenant)
    tenant
  end

  @doc """
  Sets `key` in the settings of the tenant's `postgres_cdc_rls` extension, which is not one of the
  encrypted settings, and refreshes the cached tenant.
  """
  def set_extension_setting(tenant, key, value) do
    [extension] = tenant.extensions
    extension |> Ecto.Changeset.change(settings: Map.put(extension.settings, key, value)) |> Realtime.Repo.update!()
    tenant = Realtime.Api.get_tenant_by_external_id(tenant.external_id, use_replica?: false)
    Realtime.Tenants.Cache.update_cache(tenant)
    tenant
  end

  @doc """
  Starts the tenant's tree, as the first channel to join does, and waits until it takes
  subscriptions. `extra` is merged into the tree's start arguments. The tenant gets the
  `postgres_changes_pgoutput` flag, which the tree stops without.
  """
  def start_tree(tenant, extra \\ %{}) do
    set_flag("postgres_changes_pgoutput", tenant.external_id, true)
    args = Map.merge(%{"id" => tenant.external_id, "region" => "us-east-1"}, extra)
    {:ok, sup} = PostgresChanges.start(args)
    children = Map.new(Supervisor.which_children(sup), fn {id, pid, _, _} -> {id, pid} end)

    {manager, conn, table} =
      case_wait PostgresChanges.handle_connect(args), timeout: 10_000, interval: 50 do
        {:ok, response} -> response
      else
        last -> flunk("Postgres Changes v2 never became ready: #{inspect(last)}")
      end

    %{
      sup: sup,
      poller: Map.fetch!(children, BatchWorker),
      manager: manager,
      subs_pool: conn,
      table: table,
      response: {manager, conn, table}
    }
  end

  @doc "The tenant's tree has gone from `:syn`."
  def assert_tree_stopped(tenant_id) do
    assert_eventually :syn.lookup(PostgresChanges.scope(tenant_id), tenant_id) == :undefined
  end

  @doc "The settings `PostgresChanges.handle_after_connect/4` gets for the tenant."
  def settings(tenant), do: Realtime.PostgresCdc.filter_settings("postgres_cdc_rls", tenant.extensions)

  @doc """
  Subscribes the calling process as a channel would: through the tenant's manager, registered
  through FastlaneSender with the process as its transport. Returns the subscription's binary id.
  """
  def subscribe_channel(tenant, %{response: response}, params, claims \\ %{"role" => "anon"}) do
    id = UUID.uuid1()
    claims = Map.merge(%{"exp" => System.system_time(:second) + 100_000, "iat" => 0}, claims)
    params_list = [%{id: id, params: params, channel_pid: self(), claims: claims}]

    assert {:ok, [_ | _]} =
             PostgresChanges.handle_after_connect(response, settings(tenant), params_list, tenant.external_id)

    bin_id = UUID.string_to_binary!(id)
    metadata = {:subscriber_fastlane, self(), Phoenix.Socket.V1.JSONSerializer, [{bin_id, 1}], "realtime:test", true}
    :ok = PostgresChanges.handle_subscribe(params_list, tenant.external_id, metadata: metadata)
    bin_id
  end

  @doc "The data of the next change pushed to the calling process."
  def assert_change(timeout \\ 2_000) do
    assert_receive {:socket_push, :text, frame}, timeout
    %{"event" => "postgres_changes", "payload" => %{"data" => data}} = frame |> IO.iodata_to_binary() |> Jason.decode!()
    data
  end

  @doc "The manager of a running tree, as the tree's supervisor sees it."
  def manager_pid(sup) do
    {SubscriptionManager, pid, _, _} = sup |> Supervisor.which_children() |> List.keyfind(SubscriptionManager, 0)
    pid
  end

  @doc """
  Turns on RLS for `public.test` with a policy for authenticated, by default one that lets each
  user see the rows whose details are their sub.
  """
  def policy(conn, using \\ "details = current_setting('request.jwt.claims', true)::jsonb ->> 'sub'") do
    Postgrex.query!(conn, "alter table public.test enable row level security", [])
    Postgrex.query!(conn, "create policy claims_test on public.test for select to authenticated using (#{using})", [])
  end

  @doc """
  Sends the test `{ref, measurements, metadata}` for each `event` whose metadata `keep?` accepts,
  and returns `ref`. `keep?` runs in the process that emits the event.
  """
  def attach_telemetry(event, keep? \\ fn _metadata -> true end) do
    test = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      event,
      fn _, measurements, metadata, _ -> if keep?.(metadata), do: send(test, {ref, measurements, metadata}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  @doc "`attach_telemetry/2` for the tenant's undelivered changes."
  def attach_undelivered(tenant_id),
    do: attach_telemetry([:realtime, :postgres_changes, :undelivered], &(&1[:tenant] == tenant_id))

  @doc """
  Waits until the tenant's `poller`, on `node`, streams its slot (a Postgres Changes v1 poller: has
  read its publication's tables), as a change committed before its slot exists is never read.
  Returns the poller's state.
  """
  def wait_for_poller(tenant_id, poller \\ BatchWorker, node \\ node()) do
    pid =
      case_wait :erpc.call(node, Registry, :lookup, [Module.concat(poller, Registry), tenant_id]) do
        [{pid, _}] -> pid
      else
        last -> flunk("#{inspect(poller)} never started: #{inspect(last)}")
      end

    case_wait :sys.get_state(pid) do
      %{stream: stream} = state when is_pid(stream) -> state
      %{oids: oids} = state when map_size(oids) > 0 -> state
    else
      state -> flunk("#{inspect(poller)} never streamed its slot. Last state: #{inspect(state)}")
    end
  end
end
