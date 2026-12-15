defmodule Realtime.Tenants.PolicyEvalLoaderTest do
  # Direct tests for the loader that reads a tenant's realtime.messages RLS state into the shape
  # PolicyEval.Snapshot.new/2 expects. policy_eval_differential_test.exs exercises this same code
  # against thousands of decisions; this covers the loader itself in isolation.
  use RealtimeWeb.ConnCase, async: true

  import ExUnit.CaptureLog

  alias PolicyEval.IR
  alias Realtime.Database
  alias Realtime.Tenants.PolicyEvalLoader

  setup [:checkout_tenant_and_connect]

  # What load/2 logged with the code, for this tenant only: capture_log sees every process's logs and
  # this file is async, so another test's load can log the same code at the same time.
  defp capture_loader_log(db_conn, tenant) do
    log = capture_log(fn -> assert {:ok, _snapshot} = PolicyEvalLoader.load(db_conn, tenant.external_id) end)

    log
    |> String.split("\n")
    |> Enum.filter(&(&1 =~ "PolicyEvalUnsupportedPolicies" and &1 =~ ~s(tenant_id: "#{tenant.external_id}")))
    |> Enum.join("\n")
  end

  # Runs `statements` in a transaction, then read/1 in the same one, and rolls back: tenant
  # databases are reused across tests.
  defp read_after(db_conn, statements) do
    {:error, input} =
      Postgrex.transaction(db_conn, fn conn ->
        Enum.each(statements, &Postgrex.query!(conn, &1, []))
        Postgrex.rollback(conn, PolicyEvalLoader.read(conn))
      end)

    input
  end

  # A trigger named policy_eval_trigger on realtime.messages and its function, which does nothing
  defp trigger_statements do
    [
      "CREATE FUNCTION public.policy_eval_trigger() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$",
      "CREATE TRIGGER policy_eval_trigger BEFORE INSERT ON realtime.messages FOR EACH ROW " <>
        "EXECUTE FUNCTION public.policy_eval_trigger()"
    ]
  end

  describe "read/1" do
    test "reports no unmodelled setup on a default tenant database", %{db_conn: db_conn} do
      assert read_after(db_conn, []).unmodelled_setup == []
    end

    test "reports a role that is a member of another role a policy can name", %{db_conn: db_conn} do
      assert read_after(db_conn, ["GRANT authenticated TO anon"]).unmodelled_setup == [:role_membership]
    end

    test "ignores the memberships of a role that bypasses RLS", %{db_conn: db_conn} do
      assert read_after(db_conn, ["ALTER ROLE anon BYPASSRLS", "GRANT authenticated TO anon"]).unmodelled_setup == []
    end

    test "reports a trigger on the table", %{db_conn: db_conn} do
      assert read_after(db_conn, trigger_statements()).unmodelled_setup == [:triggers]
    end

    test "ignores a disabled trigger", %{db_conn: db_conn} do
      statements = trigger_statements() ++ ["ALTER TABLE realtime.messages DISABLE TRIGGER policy_eval_trigger"]
      assert read_after(db_conn, statements).unmodelled_setup == []
    end

    test "reports every kind found, sorted", %{db_conn: db_conn} do
      statements = trigger_statements() ++ ["GRANT authenticated TO anon"]
      assert read_after(db_conn, statements).unmodelled_setup == [:role_membership, :triggers]
    end
  end

  describe "load/2" do
    test "builds a snapshot with the table's RLS flags, policies and recognised functions", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      Enum.each(PolicyEvalPolicies.user_channel_policies(:plain), &Postgrex.query!(db_conn, &1, []))

      assert {:ok, snapshot} = PolicyEvalLoader.load(db_conn, tenant.external_id)

      assert %PolicyEval.Snapshot{rls_enabled: true, rls_forced: false} = snapshot
      # As the tenant database sets them up: only service_role bypasses RLS
      assert %{
               "anon" => %{bypass_rls: false, select: true, insert: true},
               "authenticated" => %{bypass_rls: false, select: true, insert: true},
               "service_role" => %{bypass_rls: true, select: true, insert: true}
             } == snapshot.roles

      assert snapshot.policies |> Enum.map(& &1.name) |> Enum.sort() == [
               "lobby",
               "users receive on own channel",
               "users send on own channel"
             ]

      # The supabase/postgres image's auth.uid()/realtime.topic() are known bodies (Realtime.Tenants.PolicyEvalProfile),
      # so the own-channel policy, which only uses them, should be fully modelled.
      own_channel = Enum.find(snapshot.policies, &(&1.name == "users receive on own channel"))
      {ir, :bool} = own_channel.using
      assert IR.supported?(ir)
    end

    test "falls back for a function whose definition isn't a known one", %{db_conn: db_conn, tenant: tenant} do
      # Rolled back: tenant databases are reused across tests, and later ones need the image's auth.role()
      {:error, result} =
        Postgrex.transaction(db_conn, fn conn ->
          Postgrex.query!(conn, PolicyEvalPolicies.auth_jwt_statement(), [])

          Postgrex.query!(
            conn,
            "CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql AS $$ select null $$",
            []
          )

          Enum.each(PolicyEvalPolicies.user_channel_policies(), &Postgrex.query!(conn, &1, []))

          Postgrex.query!(
            conn,
            "CREATE POLICY \"by role\" ON realtime.messages FOR SELECT USING (auth.role() = 'x')",
            []
          )

          Postgrex.rollback(conn, PolicyEvalLoader.load(conn, tenant.external_id))
        end)

      assert {:ok, snapshot} = result

      by_role = Enum.find(snapshot.policies, &(&1.name == "by role"))
      {{:unsupported, {:function, "auth.role", :unknown_definition}}, :unknown} = by_role.using
    end

    test "logs what the policies can't model once, without policy names or SQL", %{db_conn: db_conn, tenant: tenant} do
      # Rolled back: tenant databases are reused across tests and across runs, and the reset between
      # tests drops the tables in `public` but not the functions.
      {:error, log} =
        Postgrex.transaction(db_conn, fn conn ->
          Postgrex.query!(conn, "CREATE TABLE public.distinct_table_name (distinct_column_name text)", [])

          Postgrex.query!(
            conn,
            "CREATE FUNCTION public.distinct_function_name() RETURNS text LANGUAGE sql AS $$ select 'x' $$",
            []
          )

          Postgrex.query!(
            conn,
            """
            CREATE POLICY "distinct policy name one" ON realtime.messages FOR SELECT TO authenticated
            USING (EXISTS (select 1 from public.distinct_table_name where distinct_column_name = 'distinct literal'))
            """,
            []
          )

          Postgrex.query!(
            conn,
            """
            CREATE POLICY "distinct policy name two" ON realtime.messages FOR INSERT TO authenticated
            WITH CHECK (public.distinct_function_name() = 'distinct literal')
            """,
            []
          )

          Postgrex.rollback(conn, capture_loader_log(conn, tenant))
        end)

      assert log =~ "PolicyEvalUnsupportedPolicies"
      # No tenant logger metadata, as that may route it to the tenant's own logs
      refute log =~ "project="
      refute log =~ "external_id="
      refute log =~ "tenant_id="
      assert log =~ "unparsed: :exists"
      assert log =~ "{:function, :other_schema, :not_allowlisted}"
      assert log =~ "cmd: \"r\""
      assert log =~ "cmd: \"a\""
      assert log =~ "permissive: true"
      refute log =~ "distinct"
    end

    test "logs nothing about unsupported policies when every policy is modelled", %{db_conn: db_conn, tenant: tenant} do
      Enum.each(PolicyEvalPolicies.user_channel_policies(:plain), &Postgrex.query!(db_conn, &1, []))

      assert capture_loader_log(db_conn, tenant) == ""
    end

    test "returns an error, not a crash, when realtime.messages hasn't been migrated" do
      tenant = TestTenantDb.checkout_tenant()
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)

      on_exit(fn ->
        if Process.alive?(db_conn) do
          try do
            GenServer.stop(db_conn, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      assert {:error, _reason} = PolicyEvalLoader.load(db_conn, tenant.external_id)
    end
  end
end
