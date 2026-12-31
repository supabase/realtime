defmodule Realtime.Integration.RtChannel.PostgresChangesV2DistributedTest do
  # Peer nodes, and a tenant row other nodes read, so it can't run alongside other tests
  use RealtimeWeb.ConnCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Extensions.PostgresCdcRls.ReplicationPoller
  alias Phoenix.Socket.Message
  alias Realtime.Database
  alias Realtime.Integration.WebsocketClient
  alias Realtime.PostgresChanges

  import PostgresChangesHelpers, only: [wait_for_poller: 1, wait_for_poller: 3]

  @moduletag :capture_log

  @pgoutput_flag "postgres_changes_pgoutput"
  @serializer Phoenix.Socket.V1.JSONSerializer
  @peer_region "ap-southeast-2"
  @change %{event: "*", schema: "public", table: "test"}

  @columns [
    %{"name" => "id", "type" => "int4"},
    %{"name" => "details", "type" => "text"},
    %{"name" => "binary_data", "type" => "bytea"}
  ]

  setup do
    tenant = TestTenantDb.checkout_tenant_unboxed(run_migrations: true)
    {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
    Integrations.setup_postgres_changes(db_conn)
    {:ok, peer} = Clustered.start(nil, extra_config: [{:realtime, :region, @peer_region}])
    %{tenant: tenant, db_conn: db_conn, peer: peer}
  end

  # The peer is alone in its region, and this node in the tenant's, so the tree starts here and
  # delivers to the channels on the peer.
  describe "channels on a peer and the tenant's tree on this node" do
    setup %{tenant: tenant, peer: peer} do
      region = Realtime.Tenants.region(tenant)
      assert_eventually :erpc.call(peer, Realtime.Nodes, :region_nodes, [region]) == [node()]
      %{tenant: set_pgoutput(tenant, true, [node(), peer])}
    end

    test "a channel gets inserts, updates and deletes in commit order, across batches too", %{
      tenant: tenant,
      db_conn: db_conn
    } do
      topic = "realtime:remote"
      join(tenant, topic, [@change], port: TestEnv.peer_http_port())
      sub_id = sub_id(@change)
      assert tree_node(tenant) == node()
      wait_for_poller(tenant.external_id)

      id = insert!(db_conn, "first")
      query!(db_conn, "update test set details = 'second' where id = $1", [id])
      query!(db_conn, "delete from test where id = $1", [id])

      common = %{"columns" => @columns, "errors" => nil, "schema" => "public", "table" => "test"}
      row = %{"id" => id, "details" => "first", "binary_data" => nil}

      for expected <- [
            %{"type" => "INSERT", "record" => row},
            %{"type" => "UPDATE", "record" => %{row | "details" => "second"}, "old_record" => %{"id" => id}},
            %{"type" => "DELETE", "old_record" => %{"id" => id}}
          ] do
        assert %{"data" => data, "ids" => [^sub_id]} = next_change(topic)
        assert Map.delete(data, "commit_timestamp") == Map.merge(common, expected)
      end

      query!(db_conn, "insert into test (details) select 'bulk' from generate_series(1, 100)")
      ids = for _ <- 1..100, do: get_in(next_change(topic), ["data", "record", "id"])
      assert ids == Enum.sort(ids)

      inserted = for n <- 1..50, do: insert!(db_conn, "single #{n}")
      assert for(_ <- inserted, do: get_in(next_change(topic), ["data", "record", "id"])) == inserted

      refute_receive %Message{event: "postgres_changes"}, 200
    end

    test "each user gets only the rows their policy lets them see", %{tenant: tenant, db_conn: db_conn} do
      PostgresChangesHelpers.policy(db_conn)

      for user <- ["alice", "bob"] do
        join(tenant, "realtime:#{user}", [@change],
          port: TestEnv.peer_http_port(),
          role: "authenticated",
          claims: %{sub: user}
        )
      end

      assert tree_node(tenant) == node()
      wait_for_poller(tenant.external_id)

      alice_row = insert!(db_conn, "alice")
      bob_row = insert!(db_conn, "bob")
      insert!(db_conn, "carol")

      assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^alice_row, "details" => "alice"}}} =
               next_change("realtime:alice")

      assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^bob_row, "details" => "bob"}}} =
               next_change("realtime:bob")

      refute_receive %Message{event: "postgres_changes"}, 200
    end

    test "when the RLS checks fail on the node of the tenant's database pool, that batch fails closed and later ones arrive once the node recovers",
         %{tenant: tenant, peer: peer, db_conn: db_conn} do
      {tenant, pool} = pool_on(peer, tenant)

      PostgresChangesHelpers.policy(db_conn)
      undelivered = PostgresChangesHelpers.attach_undelivered(tenant.external_id)

      join(tenant, "realtime:alice", [@change], role: "authenticated", claims: %{sub: "alice"})
      assert tree_node(tenant) == node()
      assert %{rls_concurrency: 2} = wait_for_poller(tenant.external_id)
      assert {:ok, ^pool} = Realtime.Tenants.Connect.lookup_or_start_connection(tenant.external_id)

      # The pool runs on the peer, which can no longer run the call.
      call = PostgresChanges.Authorizer.Checks.Call
      dir = peer |> :erpc.call(:code, :which, [call]) |> :filename.dirname()
      :erpc.call(peer, :code, :del_path, [dir])
      for unload <- [:delete, :purge], do: :erpc.call(peer, :code, unload, [call])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          insert!(db_conn, "alice")
          assert_receive {^undelivered, %{count: 1}, %{reason: :remote_check_failed}}, 5_000
        end)

      assert log =~ "[error] RlsRemoteCheckFailed: 1 checks on #{peer} failed, they get nothing"
      refute_receive %Message{event: "postgres_changes"}, 200

      true = :erpc.call(peer, :code, :add_path, [dir])

      alice_row = insert!(db_conn, "alice")

      assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^alice_row, "details" => "alice"}}} =
               next_change("realtime:alice")

      refute_receive %Message{event: "postgres_changes"}, 200
    end

    test "with the RLS checks on the node of the tenant's database pool, an insert reaches the user whose policy selects it",
         %{tenant: tenant, peer: peer, db_conn: db_conn} do
      {tenant, pool} = pool_on(peer, tenant)
      PostgresChangesHelpers.policy(db_conn)

      for user <- ["alice", "bob"] do
        join(tenant, "realtime:#{user}", [@change], role: "authenticated", claims: %{sub: user})
      end

      assert tree_node(tenant) == node()
      assert %{rls_concurrency: 2} = wait_for_poller(tenant.external_id)
      assert {:ok, ^pool} = Realtime.Tenants.Connect.lookup_or_start_connection(tenant.external_id)

      id = insert!(db_conn, "alice")

      assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^id, "details" => "alice"}}} =
               next_change("realtime:alice")

      refute_receive %Message{event: "postgres_changes"}, 200

      # What the checks cost on the peer sizes the poller's next calls.
      [{poller, _}] = Registry.lookup(PostgresChanges.BatchWorker.Registry, tenant.external_id)
      {:dictionary, dictionary} = Process.info(poller, :dictionary)

      learned =
        for {{PostgresChanges.Authorizer.Checks.Sizing, :unit_us, _relid}, us} <- dictionary, do: us

      assert [us] = learned
      assert is_integer(us)
    end
  end

  # Only the peer is in the tenant's region, so the tree starts there.
  describe "channels on this node and the tenant's tree on a peer" do
    setup %{tenant: tenant, peer: peer} do
      tenant = unboxed(fn -> PostgresChangesHelpers.set_extension_setting(tenant, "region", @peer_region) end)
      Realtime.Tenants.Cache.global_cache_update(tenant)
      assert_eventually Realtime.Nodes.region_nodes(@peer_region) == [peer]

      assert_eventually Realtime.Tenants.region(
                          :erpc.call(peer, Realtime.Tenants.Cache, :get_tenant_by_external_id, [tenant.external_id])
                        ) == @peer_region

      %{tenant: tenant}
    end

    test "when the node running the tree goes down, a channel subscribes again and gets the changes from a tree on a live node",
         %{tenant: tenant, peer: peer, db_conn: db_conn} do
      set_pgoutput(tenant, true, [node()])
      topic = "realtime:node_loss"
      join(tenant, topic, [@change])
      sub_id = sub_id(@change)
      assert tree_node(tenant) == peer
      wait_for_poller(tenant.external_id, PostgresChanges.BatchWorker, peer)

      before_id = insert!(db_conn, "before")
      assert %{"data" => %{"record" => %{"id" => ^before_id}}, "ids" => [^sub_id]} = next_change(topic)

      Clustered.kill(peer)

      assert_subscribed(topic, 30_000)
      assert tree_node(tenant) == node()
      wait_for_poller(tenant.external_id)

      after_id = insert!(db_conn, "after")

      assert %{
               "data" => %{"type" => "INSERT", "record" => %{"id" => ^after_id, "details" => "after"}},
               "ids" => [^sub_id]
             } =
               next_change(topic)

      refute_receive %Message{event: "postgres_changes"}, 200
    end

    test "channels keep the driver they joined with as the flag goes on and off, and get each change once", %{
      tenant: tenant,
      peer: peer,
      db_conn: db_conn
    } do
      tenant = set_pgoutput(tenant, false, [node(), peer])
      join(tenant, "realtime:v1", [@change], port: TestEnv.peer_http_port())
      wait_for_poller(tenant.external_id, ReplicationPoller, peer)

      tenant = set_pgoutput(tenant, true, [node()])
      join(tenant, "realtime:v2", [@change])
      assert tree_node(tenant) == peer
      wait_for_poller(tenant.external_id, PostgresChanges.BatchWorker, peer)
      assert v1_subscriptions(db_conn) == 1

      id = insert!(db_conn, "first")
      query!(db_conn, "update test set details = 'second' where id = $1", [id])
      query!(db_conn, "delete from test where id = $1", [id])

      for topic <- ["realtime:v1", "realtime:v2"] do
        assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^id, "details" => "first"}}} = next_change(topic)

        assert %{"data" => %{"type" => "UPDATE", "record" => %{"id" => ^id, "details" => "second"}}} =
                 next_change(topic)

        assert %{"data" => %{"type" => "DELETE", "old_record" => %{"id" => ^id}}} = next_change(topic)
      end

      refute_receive %Message{event: "postgres_changes"}, 300

      tenant = set_pgoutput(tenant, false, [node()])
      join(tenant, "realtime:late", [@change])
      assert v1_subscriptions(db_conn) == 2

      # Every channel subscribes again once the v2 tree is gone; only the one pinned to v2 starts it again.
      :ok = PostgresChanges.handle_stop(tenant.external_id, 5_000)
      for topic <- ["realtime:v1", "realtime:v2", "realtime:late"], do: assert_subscribed(topic)
      assert tree_node(tenant) == peer
      wait_for_poller(tenant.external_id, PostgresChanges.BatchWorker, peer)
      assert v1_subscriptions(db_conn) == 2

      id = insert!(db_conn, "last")

      for topic <- ["realtime:v1", "realtime:v2", "realtime:late"] do
        assert %{"data" => %{"type" => "INSERT", "record" => %{"id" => ^id, "details" => "last"}}} = next_change(topic)
      end

      refute_receive %Message{event: "postgres_changes"}, 300
    end
  end

  # The tenant row is outside the sandbox, so the peer reads it; changes to it have to be too.
  defp unboxed(fun), do: Sandbox.unboxed_run(Realtime.Repo, fun)

  # Sets the tenant's flag and waits until each of `nodes` resolves it.
  defp set_pgoutput(tenant, enabled, nodes) do
    {:ok, flag} = Realtime.Api.upsert_feature_flag(%{name: @pgoutput_flag, enabled: false})
    Realtime.FeatureFlags.Cache.update_cache(flag)

    {:ok, tenant} =
      unboxed(fn -> Realtime.FeatureFlags.set_tenant_flag(@pgoutput_flag, tenant.external_id, enabled) end)

    Realtime.Tenants.Cache.update_cache(tenant)

    for node <- nodes,
        do:
          assert_eventually(
            :erpc.call(node, Realtime.FeatureFlags, :enabled?, [@pgoutput_flag, tenant.external_id]) == enabled
          )

    tenant
  end

  # Joins `topic` on the node listening on `:port`, this one by default, and waits until it is
  # subscribed.
  defp join(tenant, topic, changes, opts \\ []) do
    {:ok, token} = token_valid(tenant, Keyword.get(opts, :role, "anon"), Keyword.get(opts, :claims, %{}))
    uri = uri(tenant, @serializer, opts[:port]) <> "&log_level=warning"
    {:ok, socket} = WebsocketClient.connect(self(), uri, @serializer, [{"x-api-key", token}])
    WebsocketClient.join(socket, topic, %{config: %{postgres_changes: changes}})
    assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^topic}, 5_000
    assert_subscribed(topic)
    socket
  end

  defp assert_subscribed(topic, timeout \\ 10_000) do
    "realtime:" <> channel = topic

    assert_receive %Message{
                     event: "system",
                     payload: %{
                       "channel" => ^channel,
                       "extension" => "postgres_changes",
                       "message" => "Subscribed to PostgreSQL",
                       "status" => "ok"
                     },
                     topic: ^topic
                   },
                   timeout
  end

  # The payload of the next change on `topic`, in the order the client got them.
  defp next_change(topic) do
    assert_receive %Message{event: "postgres_changes", topic: ^topic, payload: payload}, 5_000
    payload
  end

  defp sub_id(change), do: change |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end) |> :erlang.phash2()

  defp tree_node(tenant) do
    case :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id) do
      {pid, _meta} -> node(pid)
      :undefined -> nil
    end
  end

  # Gives the tenant a database pool of 3 and starts it on `peer`; returns the tenant and the pool.
  defp pool_on(peer, tenant) do
    tenant = unboxed(fn -> PostgresChangesHelpers.set_extension_setting(tenant, "db_pool", 3) end)
    Realtime.Tenants.Cache.global_cache_update(tenant)

    {:ok, pool} =
      :erpc.call(peer, Realtime.Tenants.Connect, :connect, [tenant.external_id, Realtime.Tenants.region(tenant)])

    assert node(pool) == peer
    {tenant, pool}
  end

  defp v1_subscriptions(db_conn) do
    %{rows: [[count]]} = query!(db_conn, "select count(*) from realtime.subscription")
    count
  end

  defp insert!(db_conn, details) do
    %{rows: [[id]]} = query!(db_conn, "insert into test (details) values ($1) returning id", [details])
    id
  end

  defp query!(db_conn, sql, params \\ []), do: Postgrex.query!(db_conn, sql, params)
end
