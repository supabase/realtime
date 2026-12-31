defmodule Realtime.PostgresChanges.SubscriptionManagerTest do
  # Peer nodes
  use Realtime.DataCase, async: false

  import PostgresChangesHelpers

  alias Realtime.PostgresChanges.Subscriptions

  @publication Integrations.publication()

  setup context do
    %{tenant: tenant} = Integrations.checkout_tenant_connect_and_setup_postgres_changes()
    tenant = if region = context[:tenant_region], do: set_extension_setting(tenant, "region", region), else: tenant
    tree = start_tree(tenant, Map.get(context, :tree_args, %{}))
    state = :sys.get_state(tree.manager)

    Map.merge(tree, %{tenant: tenant, pids_table: state.subscribers_pids_table})
  end

  test "publishes itself, its pool and the subscriptions table in the tenant's meta", ctx do
    %{sup: sup, manager: manager, subs_pool: conn, table: table} = ctx

    assert manager == manager_pid(sup)
    assert %{conn: ^conn, subscriptions_table: ^table} = :sys.get_state(manager)
  end

  test "records the node of each subscription id", ctx do
    {id, bin_id} = subscribe(ctx, self())
    node = node()

    assert [{_, ^bin_id, _ref, ^node}] = :ets.lookup(ctx.pids_table, self())
    assert nodes(ctx, bin_id) == [node]
    assert subscribed?(ctx, bin_id), "#{id} should be subscribed"
  end

  test "the node of a subscription id is there before the worker can see the subscription", ctx do
    %{subs_pool: conn, manager: manager, table: table} = ctx
    {:ok, params} = Subscriptions.parse_subscription_params(%{"schema" => "public", "table" => "test"})
    id = UUID.uuid1()
    bin_id = UUID.string_to_binary!(id)
    node = node()

    :sys.suspend(manager)
    on_exit(fn -> if Process.alive?(manager), do: :sys.resume(manager) end)
    list = [%{id: id, claims: %{"role" => "anon"}, subscription_params: params}]
    assert {:ok, [_]} = Subscriptions.create_in_memory(conn, @publication, list, table, manager, self())

    assert nodes(ctx, bin_id) == [node]
    :sys.resume(manager)
  end

  test "a subscriber that exits has its subscriptions removed, and only its own", ctx do
    subscriber = spawn(fn -> receive(do: (:stop -> :ok)) end)
    {_, gone} = subscribe(ctx, subscriber)
    {_, kept} = subscribe(ctx, self())

    send(subscriber, :stop)

    assert_eventually not subscribed?(ctx, gone)
    assert subscribed?(ctx, kept)
    assert [] = :ets.lookup(ctx.pids_table, subscriber)
    assert [{_, ^kept, _ref, _node}] = :ets.tab2list(ctx.pids_table)
  end

  # The subscriber runs on a peer, so the manager monitors a remote pid. Cutting the distribution
  # link delivers a real {:DOWN, ref, :process, pid, :noconnection} while the subscriber stays alive.
  # The manager forgets its ids @noconnection_grace_ms (15s) later; the test sends that message.
  test "a subscriber lost to a disconnected node keeps its subscriptions for a while, and for good if it subscribes again",
       ctx do
    %{manager: manager} = ctx
    {:ok, _peer, remote_node} = Clustered.start_disconnected()
    true = Node.connect(remote_node)
    subscriber = Node.spawn(remote_node, Process, :sleep, [:infinity])
    {id, bin_id} = subscribe(ctx, subscriber)
    {_, other} = subscribe(ctx, spawn(fn -> Process.sleep(:infinity) end))
    assert nodes(ctx, bin_id) == [remote_node]

    disconnect(manager, subscriber, remote_node)
    assert subscribed?(ctx, bin_id)

    true = Node.connect(remote_node)
    subscribe(ctx, subscriber, id)
    send(manager, {:forget, [bin_id]})
    :sys.get_state(manager)
    assert subscribed?(ctx, bin_id)

    disconnect(manager, subscriber, remote_node)
    send(manager, {:forget, [bin_id]})
    :sys.get_state(manager)
    refute subscribed?(ctx, bin_id)
    assert subscribed?(ctx, other)
  end

  test "when the publication's tables change every subscription goes and its subscribers subscribe again", ctx do
    %{manager: manager, subs_pool: conn} = ctx
    {_, bin_id} = subscribe(ctx, self())

    Postgrex.query!(conn, "drop publication if exists #{@publication}", [])
    # Every @check_oids_interval (60s)
    send(manager, :check_oids)
    :sys.get_state(manager)

    assert_receive :postgres_subscribe
    refute subscribed?(ctx, bin_id)
    assert :ets.info(ctx.pids_table, :size) == 0
  end

  test "with no subscribers for long enough it stops the tenant's tree", ctx do
    %{sup: sup, manager: manager, tenant: %{external_id: tenant_id}} = ctx
    ref = Process.monitor(sup)
    event = [:realtime, :postgres_changes, :subscribers]
    telemetry = :telemetry_test.attach_event_handlers(self(), [event])

    # Every @check_no_users_interval (60s)
    send(manager, :check_no_users)
    assert_receive {^event, ^telemetry, %{count: 0}, %{tenant: ^tenant_id}}
    refute_received {:DOWN, ^ref, _, _, _}

    # The tree stops @stop_after (10 minutes) without subscribers.
    :sys.replace_state(manager, &%{&1 | no_users_ts: 0})
    send(manager, :check_no_users)

    assert_receive {:DOWN, ^ref, :process, ^sup, _}, 5_000
    assert_tree_stopped(tenant_id)
  end

  test "once the tenant's flag is off it stops the tenant's tree on its next check, subscribers or not", ctx do
    %{sup: sup, manager: manager, tenant: %{external_id: tenant_id} = tenant} = ctx
    subscribe_channel(tenant, ctx, %{"event" => "*", "schema" => "public", "table" => "test"})
    ref = Process.monitor(sup)

    set_flag("postgres_changes_pgoutput", tenant_id, false)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Every @check_no_users_interval (60s)
        send(manager, :check_no_users)
        assert_receive {:DOWN, ^ref, :process, ^sup, _}, 5_000
      end)

    assert log =~ "[info] Stopping Postgres Changes v2 for tenant: the tenant no longer uses it"
    assert_tree_stopped(tenant_id)
  end

  # Stopping the tree from its own manager ends the manager too, so only a tree that is no longer
  # registered lets the check finish.
  test "with no subscribers and its tree no longer registered, it keeps checking", ctx do
    %{sup: sup, manager: manager, tenant: %{external_id: tenant_id}} = ctx
    :ok = :syn.unregister(Realtime.PostgresChanges.scope(tenant_id), tenant_id)
    :sys.replace_state(manager, &%{&1 | no_users_ts: 0})

    send(manager, :check_no_users)

    assert %{no_users_ts: 0, no_users_ref: no_users_ref} = :sys.get_state(manager)
    assert is_reference(no_users_ref)
    assert Process.alive?(sup)
    Supervisor.stop(sup)
  end

  @tag tenant_region: "ap-southeast-2", tree_args: %{check_region_interval: 100}
  test "in the wrong region it stops the tenant's tree", %{sup: sup, tenant: tenant} do
    ref = Process.monitor(sup)
    {:ok, _node} = Clustered.start(nil, extra_config: [{:realtime, :region, "ap-southeast-2"}])

    assert_receive {:DOWN, ^ref, :process, ^sup, _}, 5_000
    assert_tree_stopped(tenant.external_id)
  end

  test "after a restart it monitors the subscribers it finds, removing those that died meanwhile", ctx do
    %{sup: sup, manager: manager} = ctx
    alive = spawn(fn -> Process.sleep(:infinity) end)
    dying = spawn(fn -> receive(do: (:stop -> :ok)) end)
    {_, alive_id} = subscribe(ctx, alive)
    {_, dead_id} = subscribe(ctx, dying)

    # The subscriber dies while the manager can't see it, and the manager is gone before it would.
    :sys.suspend(manager)
    ref = Process.monitor(dying)
    send(dying, :stop)
    assert_receive {:DOWN, ^ref, :process, ^dying, _}
    Process.exit(manager, :kill)

    assert_eventually manager_pid(sup) not in [manager, :restarting, :undefined]
    assert_eventually not subscribed?(ctx, dead_id)
    assert subscribed?(ctx, alive_id)
  end

  defp subscribe(%{subs_pool: conn, manager: manager, table: table}, subscriber, id \\ UUID.uuid1()) do
    {:ok, params} = Subscriptions.parse_subscription_params(%{"schema" => "public", "table" => "test"})
    list = [%{id: id, claims: %{"role" => "anon"}, subscription_params: params}]

    assert {:ok, [_ | _]} = Subscriptions.create_in_memory(conn, @publication, list, table, manager, subscriber)

    :sys.get_state(manager)
    {id, UUID.string_to_binary!(id)}
  end

  # Dropping the link fires every monitor across it with :noconnection. The monitor leaves
  # Process.info/2 once the :DOWN signal is a message, so a :sys.get_state/1 after it runs after
  # the :DOWN handler.
  defp disconnect(manager, subscriber, remote_node) do
    true = Node.disconnect(remote_node)
    assert_eventually {:process, subscriber} not in elem(Process.info(manager, :monitors), 1)
    :sys.get_state(manager)
  end

  defp subscribed?(%{table: table}, bin_id), do: :ets.select(table, [{{{bin_id, :_, :_}, :_}, [], [true]}]) != []

  defp nodes(%{table: table}, bin_id), do: :ets.select(table, [{{{bin_id, :_, :_}, %{node: :"$1"}}, [], [:"$1"]}])
end
