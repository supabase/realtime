defmodule Realtime.PostgresChanges.BatchWorkerTest do
  # Global stubs and call tracing
  use Realtime.DataCase, async: false
  use Mimic

  import ExUnit.CaptureLog
  import PostgresChangesHelpers

  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.BatchWorker
  alias Realtime.PostgresChanges.ReplicationConnection
  alias Realtime.PostgresChanges.Replications
  alias Realtime.Tenants.Connect

  setup :set_mimic_from_context

  @insert %{"event" => "INSERT", "schema" => "public", "table" => "test"}
  @no_wal_sender {:error, "No free replication connection for Postgres Changes"}

  setup do
    %{tenant: tenant, db_conn: conn} = Integrations.checkout_tenant_connect_and_setup_postgres_changes()
    %{tenant: tenant, conn: conn}
  end

  describe "starting" do
    test "streams a temporary pgoutput slot when the server supports it, and tells subscribers it is ready", %{
      tenant: tenant,
      conn: conn
    } do
      %{poller: poller} = start_tree(tenant)
      %{slot_name: slot_name} = wait_streaming(poller)

      assert String.starts_with?(slot_name, settings(tenant)["slot_name"] <> "_v2")

      assert %{rows: [["pgoutput", true, true]]} =
               Postgrex.query!(
                 conn,
                 "select plugin, temporary, active from pg_replication_slots where slot_name = $1",
                 [
                   slot_name
                 ]
               )

      assert [{^poller, nil}] = Registry.lookup(BatchWorker.Registry, tenant.external_id)
      assert {_, %{poller: :ready}} = :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id)
    end

    test "is not ready for subscribers until its slot exists", %{tenant: tenant, conn: conn} do
      test_pid = self()

      stub(ReplicationConnection, :start, fn worker, opts ->
        send(test_pid, {:starting, self()})
        receive do: (:go -> :ok)
        Mimic.call_original(ReplicationConnection, :start, [worker, opts])
      end)

      args = %{"id" => tenant.external_id, "region" => "us-east-1"}
      set_flag("postgres_changes_pgoutput", tenant.external_id, true)
      {:ok, _sup} = PostgresChanges.start(args)
      assert_receive {:starting, poller}, 5_000

      assert {_, %{poller: nil}} = :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id)
      assert PostgresChanges.handle_connect(args) == nil
      assert slots(conn, tenant) == 0

      send(poller, :go)
      assert_eventually match?({:ok, _}, PostgresChanges.handle_connect(args))
    end

    test "an empty publication starts no stream but is ready, and a table added to it starts one", %{
      tenant: tenant,
      conn: conn
    } do
      Postgrex.query!(conn, "create publication batch_worker_empty", [])
      tenant = set_extension_setting(tenant, "publication", "batch_worker_empty")

      %{poller: poller} = start_tree(tenant)
      assert %{stream: nil, check_oid_ref: check_oid_ref} = :sys.get_state(poller)
      assert is_reference(check_oid_ref)
      assert slots(conn, tenant) == 0

      Postgrex.query!(conn, "alter publication batch_worker_empty add table public.test", [])
      # Every @check_oids_interval (60s)
      send(poller, :check_oids)
      wait_streaming(poller)
    end

    # The test databases run one Postgres version, newer than the minors without the fix.
    test "on a server without the relcache fix, subscribing fails and no slot is created", %{
      tenant: tenant,
      conn: conn
    } do
      stub(Replications, :server_version_num, fn _ -> {:ok, 150_001} end)
      args = %{"id" => tenant.external_id, "region" => "us-east-1"}

      log =
        capture_log(fn ->
          {:ok, _sup} = PostgresChanges.start(args)

          assert_eventually PostgresChanges.handle_connect(args) ==
                              {:error, "Postgres Changes requires Postgres 15.3+; upgrade the database"}
        end)

      assert log =~ "[error] PostgresChangesUnsupportedVersion: server_version_num"
      [{poller, nil}] = Registry.lookup(BatchWorker.Registry, tenant.external_id)
      assert %{conn: nil, stream: nil} = :sys.get_state(poller)
      assert slots(conn, tenant) == 0
    end

    # A query on a live connection that fails can't be brought about from outside.
    test "a server version that can't be read fails subscribing until a retry reads it", %{tenant: tenant} do
      reads = :counters.new(1, [])

      stub(Replications, :server_version_num, fn conn ->
        :counters.add(reads, 1, 1)

        if :counters.get(reads, 1) == 1,
          do: {:error, %Postgrex.Error{message: "boom"}},
          else: Mimic.call_original(Replications, :server_version_num, [conn])
      end)

      log = capture_log(fn -> start_tree(tenant) end)

      assert log =~ "PostgresChangesVersionCheckFailed"
      assert :counters.get(reads, 1) == 2
      assert {_, %{poller: :ready}} = :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id)
    end

    test "while no replication connection is free, joins fail with an error and the worker keeps trying", %{
      tenant: tenant
    } do
      free = :atomics.new(1, [])

      stub(ReplicationConnection, :start, fn worker, opts ->
        if :atomics.get(free, 1) == 1,
          do: Mimic.call_original(ReplicationConnection, :start, [worker, opts]),
          else: {:error, :max_wal_senders_reached}
      end)

      args = %{"id" => tenant.external_id, "region" => "us-east-1"}
      set_flag("postgres_changes_pgoutput", tenant.external_id, true)

      capture_log(fn ->
        {:ok, _sup} = PostgresChanges.start(args)
        [{poller, nil}] = Registry.lookup(BatchWorker.Registry, tenant.external_id)
        wait!(:sys.get_state(poller).retry_count > 0, timeout: 5_000, interval: 10)
        # As after the retries before it
        :sys.replace_state(poller, &%{&1 | retry_count: 6})
        send(poller, :retry)

        assert_eventually PostgresChanges.handle_connect(args) == @no_wal_sender
        assert Process.alive?(poller)

        :atomics.put(free, 1, 1)
        wait!(match?({:ok, _}, PostgresChanges.handle_connect(args)), timeout: 10_000, interval: 50)
      end)
    end
  end

  describe "streaming" do
    test "delivers the changes a subscription asks for, and acknowledges them once delivered", %{
      tenant: tenant,
      conn: conn
    } do
      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      %{slot_name: slot_name} = wait_streaming(tree.poller)
      before = lsn(conn, "pg_current_wal_lsn()")

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])
      Postgrex.query!(conn, "update public.test set details = 'b' where id = 1", [])

      assert %{"type" => "INSERT", "record" => %{"id" => 1, "details" => "a"}} = assert_change()
      refute_receive {:socket_push, _, _}, 200
      wait!(confirmed_flush(conn, slot_name) > before, timeout: 5_000, interval: 20)
    end

    test "a stream that stops is logged and retried, and the retry streams a new slot", %{tenant: tenant, conn: conn} do
      tenant_id = tenant.external_id
      failed = attach_telemetry([:realtime, :postgres_changes, :poller, :read, :exception], &(&1.tenant == tenant_id))

      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      %{stream: stream} = wait_streaming(tree.poller)

      log =
        capture_log(fn ->
          Process.exit(stream, :kill)
          assert_receive {^failed, _, %{reason: :killed}}, 2_000
          wait!(match?(%{stream: new} when is_pid(new) and new != stream, :sys.get_state(tree.poller)), timeout: 5_000)
        end)

      assert log =~ "PoolingReplicationError: the stream stopped: :killed"
      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'after')", [])
      assert %{"type" => "INSERT", "record" => %{"id" => 1, "details" => "after"}} = assert_change(5_000)
    end

    test "a batch waits until its transactions are visible", %{tenant: tenant, conn: conn} do
      settles = :counters.new(1, [])

      stub(Replications, :settle, fn conn, xids, relids ->
        :counters.add(settles, 1, 1)

        with {:ok, settled} <- Mimic.call_original(Replications, :settle, [conn, xids, relids]),
             do: {:ok, %{settled | visible?: settled.visible? and :counters.get(settles, 1) > 3}}
      end)

      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      wait_streaming(tree.poller)

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'visible')", [])
      assert %{"record" => %{"id" => 1}} = assert_change()
      assert :counters.get(settles, 1) == 4
    end

    test "a database pool of one runs the RLS checks and the batch's queries on the Connect pool, one call at a time",
         %{tenant: tenant, conn: conn} do
      tree = start_tree(set_extension_setting(tenant, "db_pool", 1))
      subscribe_channel(tenant, tree, @insert)
      wait_streaming(tree.poller)
      trace_authorize(tree.poller)

      Postgrex.query!(conn, "insert into public.test (id) values (1)", [])
      assert_change()

      {:ok, pool} = Connect.lookup_or_start_connection(tenant.external_id)
      assert {^pool, opts} = authorize_call()
      assert %{pool: ^pool, concurrency: 1} = opts[:rls_pool]
    end

    test "without a Connect pool the batch is held unacknowledged for longer than the retry limit, so nothing is lost",
         %{
           tenant: tenant,
           conn: conn
         } do
      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      %{slot_name: slot_name} = wait_streaming(tree.poller)

      unavailable = :atomics.new(1, [])
      :atomics.put(unavailable, 1, 1)
      lookups = :counters.new(1, [])

      stub(Connect, :lookup_or_start_connection, fn tenant_id ->
        :counters.add(lookups, 1, 1)

        if :atomics.get(unavailable, 1) == 1,
          do: {:error, :tenant_database_unavailable},
          else: Mimic.call_original(Connect, :lookup_or_start_connection, [tenant_id])
      end)

      log =
        capture_log(fn ->
          Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'kept')", [])
          wait!(:counters.get(lookups, 1) > 0, timeout: 5_000, interval: 10)
          held = confirmed_flush(conn, slot_name)

          # Without waiting out each backoff
          for _ <- 1..8, do: send(tree.poller, :batch_step)
          assert %{retry_count: 0, batch: %{}} = :sys.get_state(tree.poller)
          assert :counters.get(lookups, 1) > 8

          assert confirmed_flush(conn, slot_name) == held
          refute_received {:socket_push, _, _}
          :atomics.put(unavailable, 1, 0)

          assert %{"type" => "INSERT", "record" => %{"id" => 1, "details" => "kept"}} = assert_change(10_000)
        end)

      assert log =~ "[error] RlsPoolUnavailable: :tenant_database_unavailable"
      assert %{retry_count: 0} = :sys.get_state(tree.poller)
    end
  end

  # ALTER SYSTEM needs the docker backend. OrioleDB transactions can't wait until they are visible.
  describe "behind a synchronous standby" do
    @describetag :requires_docker_backend
    @describetag :skip_orioledb

    setup %{tenant: tenant} do
      on_exit(fn ->
        {:ok, reset} = Realtime.Database.connect(tenant, "realtime_test", :stop)
        Postgrex.query(reset, "select pg_cancel_backend(pid) from (#{waiting_in_syncrep()}) w", [])
        Postgrex.query(reset, "alter system reset synchronous_standby_names", [])
        Postgrex.query(reset, "select pg_reload_conf()", [])
      end)
    end

    test "a commit waiting for a standby that isn't there is delivered once it is visible", %{
      tenant: tenant,
      conn: conn
    } do
      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      %{slot_name: slot_name} = wait_streaming(tree.poller)
      assert {:ok, %{synchronous_standby: false, cap: nil}} = Replications.ack_cap(conn, slot_name)

      synchronous_standby_names(conn, "FIRST 1 (absent_standby)")
      assert {:ok, %{synchronous_standby: true, cap: nil}} = Replications.ack_cap(conn, slot_name)
      waiting = commit_waiting_for_standby(tenant, conn)

      refute_receive {:socket_push, _, _}, 500
      Postgrex.query!(conn, "select pg_cancel_backend($1)", [waiting])

      assert %{"type" => "INSERT", "record" => %{"details" => "waits"}} = assert_change(5_000)
    end

    test "as a standby candidate with no other standby, the stream never releases a commit", %{
      tenant: tenant,
      conn: conn
    } do
      tree = start_tree(tenant)
      subscribe_channel(tenant, tree, @insert)
      %{slot_name: slot_name} = wait_streaming(tree.poller)

      synchronous_standby_names(conn, "FIRST 1 (realtime_postgres_changes)")
      assert_eventually {:ok, %{synchronous_standby: true, cap: 0}} = Replications.ack_cap(conn, slot_name)
      waiting = commit_waiting_for_standby(tenant, conn)

      refute_receive {:socket_push, _, _}, 2_000
      held = confirmed_flush(conn, slot_name)
      assert held < lsn(conn, "pg_current_wal_lsn()")
      assert %{num_rows: 1} = Postgrex.query!(conn, waiting_in_syncrep(), [])

      Postgrex.query!(conn, "select pg_cancel_backend($1)", [waiting])
      assert %{"type" => "INSERT", "record" => %{"details" => "waits"}} = assert_change(5_000)
      Process.sleep(200)
      assert confirmed_flush(conn, slot_name) == held
    end
  end

  defp wait_streaming(poller) do
    case_wait :sys.get_state(poller), timeout: 5_000, interval: 20 do
      %{stream: stream} = state when is_pid(stream) -> state
    else
      state -> flunk("the worker never streamed its slot: #{inspect(state)}")
    end
  end

  defp synchronous_standby_names(conn, names) do
    Postgrex.query!(conn, "alter system set synchronous_standby_names = '#{names}'", [])
    Postgrex.query!(conn, "select pg_reload_conf()", [])
    assert_eventually %{rows: [[^names]]} = Postgrex.query!(conn, "show synchronous_standby_names", [])
  end

  # Returns the pid of a backend whose INSERT has committed locally and waits for the standby.
  defp commit_waiting_for_standby(tenant, conn) do
    {:ok, writer} = Realtime.Database.connect(tenant, "realtime_test", :stop)
    spawn(fn -> Postgrex.query(writer, "insert into public.test (details) values ('waits')", [], timeout: 30_000) end)

    case_wait Postgrex.query!(conn, waiting_in_syncrep(), []), timeout: 5_000, interval: 20 do
      %{rows: [[pid]]} -> pid
    end
  end

  defp waiting_in_syncrep do
    "select pid from pg_stat_activity where wait_event = 'SyncRep' and backend_type = 'client backend'"
  end

  defp slots(conn, tenant) do
    %{rows: [[count]]} =
      Postgrex.query!(
        conn,
        "select count(*)::int from pg_replication_slots where database = current_database() and slot_name like $1",
        [settings(tenant)["slot_name"] <> "_v2%"]
      )

    count
  end

  defp lsn(conn, expression) do
    %{rows: [[lsn]]} = Postgrex.query!(conn, "select (#{expression}) - '0/0'", [])
    Decimal.to_integer(lsn)
  end

  defp confirmed_flush(conn, slot_name) do
    %{rows: [[lsn]]} =
      Postgrex.query!(conn, "select confirmed_flush_lsn - '0/0' from pg_replication_slots where slot_name = $1", [
        slot_name
      ])

    Decimal.to_integer(lsn)
  end

  # Traces the worker's authorize calls to the test, which takes their conn and options with authorize_call/0.
  defp trace_authorize(poller) do
    mfa = {Replications, :authorize, 4}
    :erlang.trace_pattern(mfa, true, [:global])
    :erlang.trace(poller, true, [:call, {:tracer, self()}])
    on_exit(fn -> :erlang.trace_pattern(mfa, false, [:global]) end)
  end

  defp authorize_call do
    receive do
      {:trace, _, :call, {Replications, :authorize, [conn, _changes, _subscriptions, opts]}} -> {conn, opts}
    after
      2_000 -> flunk("no authorize call within 2s")
    end
  end
end
