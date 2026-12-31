defmodule Realtime.Tenants.MigrationsTest do
  # Can't use async: true because Cachex does not work well with Ecto Sandbox
  use Realtime.DataCase, async: false
  use Mimic

  setup :set_mimic_from_context

  import ExUnit.CaptureLog

  alias Realtime.Database
  alias Realtime.Repo
  alias Realtime.Tenants.Cache
  alias Realtime.Tenants.Migrations

  setup do
    Cachex.clear(Realtime.FeatureFlags.Cache)
    :ok
  end

  describe "run_migrations/1" do
    setup do
      stub(Migrations, :load_db_dump?, fn migrations_ran, repo ->
        migrations_ran == 0 and Migrations.schema_migrations_empty?(repo)
      end)

      :ok
    end

    test "migrations for a given tenant only run once" do
      tenant = TestTenantDb.checkout_tenant()

      res =
        for _ <- 0..10 do
          Task.async(fn -> Migrations.run_migrations(tenant) end)
        end
        |> Task.await_many()
        |> Enum.uniq()

      assert [:ok] = res
    end

    test "the migrations process is labeled with the tenant" do
      tenant = TestTenantDb.checkout_tenant()
      test_pid = self()

      stub(Migrations, :load_db_dump?, fn migrations_ran, repo ->
        send(test_pid, {:label, :proc_lib.get_label(self())})
        call_original(Migrations, :load_db_dump?, [migrations_ran, repo])
      end)

      assert Migrations.run_migrations(tenant) == :ok

      tenant_id = tenant.external_id
      assert_receive {:label, {Migrations, ^tenant_id}}
    end

    test "migrations run if tenant has migrations_ran set to 0" do
      tenant = TestTenantDb.checkout_tenant()

      assert Migrations.run_migrations(tenant) == :ok

      assert_eventually(
        Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == Enum.count(Migrations.migrations())
      )
    end

    test "migrations do not run if tenant has migrations_ran at the count of all migrations" do
      tenant = tenant_fixture(%{migrations_ran: Enum.count(Migrations.migrations())})
      assert Migrations.run_migrations(tenant) == :noop
    end

    test "runs every migration step sequentially when migrations_ran is already greater than 0" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}
      total = Enum.count(Migrations.migrations())

      :telemetry.attach(
        "sequential-migrator-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("sequential-migrator-test") end)

      assert Migrations.run_migrations(tenant) == :ok
      assert_receive {:migrations_metadata, :migrator, ^total}

      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total
    end

    test "creates realtime types even when same-named types exist in other schemas" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}
      total = Enum.count(Migrations.migrations())
      type_names = ~w(equality_op user_defined_filter action wal_rls wal_column)

      # Every table has a same-named row type in pg_type
      {:ok, conn} = Database.connect(tenant, "realtime_test", :stop)
      for name <- type_names, do: Postgrex.query!(conn, "CREATE TABLE public.#{name} (id int)", [])

      assert Migrations.run_migrations(tenant) == :ok
      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total

      for name <- type_names do
        assert %{rows: [[true]]} =
                 Postgrex.query!(conn, "SELECT to_regtype($1) IS NOT NULL", ["realtime.#{name}"])
      end
    end

    test "reconciles migrations_ran instead of reloading the dump when the database is already migrated" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      assert Migrations.run_migrations(tenant) == :ok

      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total

      :telemetry.attach(
        "reconcile-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("reconcile-test") end)

      stale_tenant = %{tenant | migrations_ran: 0}
      assert Migrations.run_migrations(stale_tenant) == :ok
      assert_receive {:migrations_metadata, :migrator, 0}

      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total
    end

    @tag :skip_orioledb
    test "loads the bundled dump for a brand-new tenant" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      :telemetry.attach(
        "tenant-db-dump-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("tenant-db-dump-test") end)

      assert Migrations.run_migrations(tenant) == :ok
      assert_receive {:migrations_metadata, :dump, ^total}
    end

    @tag :skip_orioledb
    test "treats a missing schema_migrations table as empty and loads the dump for a new tenant" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      {:ok, conn} = Database.connect(tenant, "realtime_test", :stop)
      Postgrex.query!(conn, "DROP TABLE IF EXISTS realtime.schema_migrations", [])
      GenServer.stop(conn)

      :telemetry.attach(
        "undefined-table-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("undefined-table-test") end)

      assert Migrations.run_migrations(tenant) == :ok
      assert_receive {:migrations_metadata, :dump, ^total}

      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total
    end

    @tag :skip_orioledb
    test "loading the bundled dump leaves schema_migrations writable only by supabase_admin" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      :telemetry.attach(
        "dump-schema-migrations-grants-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("dump-schema-migrations-grants-test") end)

      assert Migrations.run_migrations(tenant) == :ok
      assert_receive {:migrations_metadata, :dump, ^total}

      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)
      {:ok, admin_conn} = Database.connect_db(%{settings | username: "supabase_admin"})
      {:ok, postgres_conn} = Database.connect_db(%{settings | username: "postgres"})

      assert schema_migrations_grants(admin_conn) == []

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               Postgrex.query(postgres_conn, "TRUNCATE realtime.schema_migrations", [])
    end

    test "revokes the schema_migrations grants a tenant provisioned from an older dump still has" do
      tenant = TestTenantDb.checkout_tenant(run_migrations: true)
      total = Enum.count(Migrations.migrations())
      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)
      {:ok, conn} = Database.connect_db(%{settings | username: "supabase_admin"})

      Postgrex.query!(conn, "GRANT ALL ON realtime.schema_migrations TO postgres, dashboard_user", [])
      Postgrex.query!(conn, "DELETE FROM realtime.schema_migrations WHERE version = 20261029120000", [])

      assert Migrations.run_migrations(%{tenant | migrations_ran: total - 1}) == :ok

      assert schema_migrations_grants(conn) == []
    end

    @tag :skip_orioledb
    test "loading the bundled dump lets postgres manage realtime.messages policies" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      :telemetry.attach(
        "dump-messages-policy-test",
        [:realtime, :tenants, :migrations, :stop],
        fn _event, _measurements, metadata, %{pid: pid} ->
          send(pid, {:migrations_metadata, metadata.source, metadata.migrations_executed})
        end,
        %{pid: self()}
      )

      on_exit(fn -> :telemetry.detach("dump-messages-policy-test") end)

      assert Migrations.run_migrations(tenant) == :ok
      assert_receive {:migrations_metadata, :dump, ^total}

      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)
      {:ok, postgres_conn} = Database.connect_db(%{settings | username: "postgres"})

      # Rolled back on success, so the probe policy never stays behind. A refusal raises instead.
      assert {:error, :created} =
               Postgrex.transaction(postgres_conn, fn conn ->
                 Postgrex.query!(
                   conn,
                   "CREATE POLICY dump_messages_policy_test ON realtime.messages FOR SELECT TO authenticated USING (true)",
                   []
                 )

                 Postgrex.rollback(conn, :created)
               end)
    end

    @tag :requires_no_supautils_policy_grants
    test "grants supabase_realtime_admin to postgres when an older dump left a tenant without it" do
      tenant = TestTenantDb.checkout_tenant(run_migrations: true)
      total = Enum.count(Migrations.migrations())
      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)
      {:ok, conn} = Database.connect_db(%{settings | username: "supabase_admin"})

      Postgrex.query!(conn, "REVOKE supabase_realtime_admin FROM postgres", [])
      Postgrex.query!(conn, "DELETE FROM realtime.schema_migrations WHERE version = 20261221120000", [])

      assert Migrations.run_migrations(%{tenant | migrations_ran: total - 1}) == :ok

      assert %Postgrex.Result{rows: [[true]]} =
               Postgrex.query!(conn, "SELECT pg_has_role('postgres', 'supabase_realtime_admin', 'MEMBER')", [])
    end

    test "builds the filters_hash index when supabase_admin's default privileges withhold EXECUTE from the owner" do
      tenant = TestTenantDb.checkout_tenant(run_migrations: true)
      total = Enum.count(Migrations.migrations())
      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)
      {:ok, conn} = Database.connect_db(%{settings | username: "supabase_admin"})

      # With the realtime schema's own default grants in place, a function supabase_admin creates
      # there grants EXECUTE to neither PUBLIC nor its owner, and ALTER OWNER hands that ACL to
      # supabase_realtime_admin, the role the index build runs as. The build only checks EXECUTE
      # once it evaluates the expression, so the table needs a row.
      Postgrex.query!(
        conn,
        "ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC, supabase_admin",
        []
      )

      on_exit(fn ->
        {:ok, conn} = Database.connect_db(%{settings | username: "supabase_admin"})

        Postgrex.query!(
          conn,
          "ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin GRANT EXECUTE ON FUNCTIONS TO PUBLIC, supabase_admin",
          []
        )
      end)

      Postgrex.query!(conn, "DROP INDEX realtime.subscription_subscription_id_entity_filters_hash_key", [])
      Postgrex.query!(conn, "DROP FUNCTION realtime.filters_hash(realtime.user_defined_filter[])", [])
      Postgrex.query!(conn, "DELETE FROM realtime.schema_migrations WHERE version = 20261027120000", [])

      Postgrex.query!(
        conn,
        """
        INSERT INTO realtime.subscription (subscription_id, entity, claims)
        VALUES (gen_random_uuid(), 'realtime.messages'::regclass, '{"role": "authenticated"}')
        """,
        []
      )

      assert Migrations.run_migrations(%{tenant | migrations_ran: total - 1}) == :ok

      assert %{rows: [[true]]} =
               Postgrex.query!(
                 conn,
                 "SELECT to_regclass('realtime.subscription_subscription_id_entity_filters_hash_key') IS NOT NULL",
                 []
               )
    end

    test "falls back to sequential migrations without crashing when the schema_migrations check errors unexpectedly" do
      tenant = TestTenantDb.checkout_tenant()
      total = Enum.count(Migrations.migrations())

      expect(Repo, :query, fn "SELECT count(*)::int FROM realtime.schema_migrations", [], _opts ->
        {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}}
      end)

      log =
        capture_log(fn ->
          assert Migrations.run_migrations(tenant) == :ok
        end)

      assert log =~ "TenantMigrationsRanCheckFailed"

      assert_eventually Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == total
    end

    test "does not check the database when migrations_ran is already greater than 0" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}

      reject(&Repo.query/3)

      assert Migrations.run_migrations(tenant) == :ok
    end
  end

  describe "run_migrations_async/1" do
    test "returns immediately and runs migrations in the background" do
      tenant = TestTenantDb.checkout_tenant()

      assert Migrations.run_migrations_async(tenant) == :ok

      assert_eventually(
        Cache.get_tenant_by_external_id(tenant.external_id).migrations_ran == Enum.count(Migrations.migrations())
      )
    end

    test "does not run if tenant has migrations_ran equal to count of all migrations" do
      tenant = tenant_fixture(%{migrations_ran: Enum.count(Migrations.migrations())})
      assert Migrations.run_migrations_async(tenant) == :noop
    end
  end

  describe "run_migrations?/1" do
    test "returns true if migrations_ran is lower than existing migrations" do
      tenant = tenant_fixture(%{migrations_ran: 0})
      assert Migrations.run_migrations?(tenant)

      tenant = tenant_fixture(%{migrations_ran: Enum.count(Migrations.migrations()) - 1})
      assert Migrations.run_migrations?(tenant)
    end

    test "returns false if migrations_ran is count of all migrations" do
      tenant = tenant_fixture(%{migrations_ran: Enum.count(Migrations.migrations())})
      refute Migrations.run_migrations?(tenant)
    end
  end

  describe "telemetry" do
    setup do
      events = [
        [:realtime, :tenants, :migrations, :start],
        [:realtime, :tenants, :migrations, :stop],
        [:realtime, :tenants, :migrations, :exception]
      ]

      :telemetry.attach_many(__MODULE__, events, &__MODULE__.handle_telemetry/4, pid: self())
      on_exit(fn -> :telemetry.detach(__MODULE__) end)

      :ok
    end

    test "emits start event metadata" do
      tenant = TestTenantDb.checkout_tenant()
      external_id = tenant.external_id

      assert Migrations.run_migrations(tenant) == :ok

      assert_receive {:telemetry, [:realtime, :tenants, :migrations, :start], %{system_time: _},
                      %{external_id: ^external_id, hostname: hostname}}

      assert is_binary(hostname)
    end

    test "emits stop event with metadata" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}
      external_id = tenant.external_id

      assert Migrations.run_migrations(tenant) == :ok

      total = Enum.count(Migrations.migrations())

      assert_receive {:telemetry, [:realtime, :tenants, :migrations, :stop], %{duration: duration},
                      %{external_id: ^external_id, hostname: hostname, migrations_executed: ^total}}

      assert is_binary(hostname)
      assert is_integer(duration) and duration >= 0
    end

    test "emits exception event tagged with postgrex error on postgres errors" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}
      external_id = tenant.external_id

      error = %Postgrex.Error{postgres: %{code: :undefined_column}}
      expect(Ecto.Migrator, :run, fn _, _, _, _ -> raise error end)

      Migrations.run_migrations(tenant)

      assert_receive {:telemetry, [:realtime, :tenants, :migrations, :exception], %{duration: _},
                      %{external_id: ^external_id, error_code: :undefined_column, kind: :error, reason: ^error}}
    end

    test "tags connection errors with connection_error code" do
      tenant = %{TestTenantDb.checkout_tenant() | migrations_ran: 1}
      external_id = tenant.external_id

      error = %DBConnection.ConnectionError{message: "ssl send: closed"}
      expect(Ecto.Migrator, :run, fn _, _, _, _ -> raise error end)

      Migrations.run_migrations(tenant)

      assert_receive {:telemetry, [:realtime, :tenants, :migrations, :exception], _,
                      %{external_id: ^external_id, error_code: :connection_error}}
    end
  end

  def handle_telemetry(event, measurements, metadata, pid: pid) do
    send(pid, {:telemetry, event, measurements, metadata})
  end

  defp schema_migrations_grants(conn) do
    %Postgrex.Result{rows: rows} =
      Postgrex.query!(
        conn,
        """
        SELECT acl.grantee::regrole::text, acl.privilege_type
        FROM pg_class c, aclexplode(c.relacl) acl
        WHERE c.oid = 'realtime.schema_migrations'::regclass AND acl.grantee <> c.relowner
        """,
        []
      )

    rows
  end
end
