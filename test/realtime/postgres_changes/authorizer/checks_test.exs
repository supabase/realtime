defmodule Realtime.PostgresChanges.Authorizer.ChecksTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  import ExUnit.CaptureLog

  alias Realtime.PostgresChanges.Authorizer.Checks
  alias Realtime.PostgresChanges.Authorizer.Checks.Sizing

  describe "claim settings and role order in RLS checks" do
    setup %{conn: conn} do
      Postgrex.query!(conn, "alter table public.test enable row level security", [])
      :ok
    end

    @sub_policy "details = current_setting('request.jwt.claim.sub', true)"
    @uid_a "00000000-0000-0000-0000-00000000000a"
    @uid_b "00000000-0000-0000-0000-00000000000b"

    # Calls check_rls_batch directly with one row set of public.test rows 1..3 (i = id - 1), one check
    # per {role, claims, sub}; returns %{check => visible} for the checks that answered.
    defp call_checks(conn, checks) do
      row_set = for id <- 1..3, do: %{i: id - 1, k: %{id: "#{id}"}}

      Postgrex.query!(
        conn,
        "insert into public.test (id, details) values (1, 'alice'), (2, 'bob'), (3, 'public') on conflict (id) do nothing",
        []
      )

      n = length(checks)
      subs = Enum.map(checks, &elem(&1, 2))

      %{rows: rows} =
        Postgrex.query!(
          conn,
          "select check_idx, visible from realtime.check_rls_batch('public.test', $1, $2, $3, $4, $5, $6)",
          [
            [Jason.encode!(row_set)],
            Enum.to_list(0..(n - 1)),
            Enum.map(checks, &elem(&1, 0)),
            Enum.map(checks, &elem(&1, 1)),
            List.duplicate(0, n),
            subs
          ]
        )

      Map.new(rows, fn [check, visible] -> {check, Enum.sort(visible)} end)
    end

    test "a check without a sub doesn't see the previous check's", %{conn: conn} do
      policy(conn, @sub_policy)

      checks = [
        {"authenticated", ~s({"sub":"alice"}), "alice"},
        {"authenticated", "{}", nil},
        {"authenticated", ~s({"sub":"bob"}), "bob"},
        {"authenticated", "{}", ""},
        {"authenticated", ~s({"sub":"bob"}), "bob"}
      ]

      assert call_checks(conn, checks) == %{0 => [0], 1 => [], 2 => [1], 3 => [], 4 => [1]}
    end

    test "a check that raises fails closed alone, and the others keep their own sub",
         %{conn: conn} do
      policy(conn, "#{@sub_policy} and (current_setting('request.jwt.claims', true)::jsonb ->> 'x') is null")

      checks = [
        {"authenticated", ~s({"sub":"alice"}), "alice"},
        {"authenticated", "not json", "alice"},
        {"authenticated", "{}", nil},
        {"authenticated", ~s({"sub":"bob"}), "bob"}
      ]

      assert call_checks(conn, checks) == %{0 => [0], 2 => [], 3 => [1]}
    end

    test "the claim settings are cleared at the end and don't come from before the call",
         %{conn: conn} do
      policy(conn, @sub_policy)

      Postgrex.transaction(conn, fn tx ->
        Postgrex.query!(tx, "select set_config('request.jwt.claim.sub', 'alice', true)", [])
        assert call_checks(tx, [{"authenticated", "{}", nil}]) == %{0 => []}

        assert %{rows: [["", ""]]} =
                 Postgrex.query!(
                   tx,
                   "select current_setting('request.jwt.claim.sub', true), current_setting('request.jwt.claim.role', true)",
                   []
                 )
      end)
    end

    test "the role is set as request.jwt.claim.role for each check", %{conn: conn} do
      Postgrex.query!(
        conn,
        "create policy by_claim_role on public.test for select to anon, authenticated using (details = 'public' and current_setting('request.jwt.claim.role', true) = 'anon')",
        []
      )

      checks = [{"authenticated", "{}", ""}, {"anon", "{}", ""}, {"authenticated", "{}", ""}]
      assert call_checks(conn, checks) == %{0 => [], 1 => [2], 2 => []}
    end

    test "checks with mixed roles answer as they would one by one, each under its own sub", %{conn: conn} do
      policy(conn, @sub_policy)

      Postgrex.query!(
        conn,
        "create policy anon_public on public.test for select to anon using (details = 'public')",
        []
      )

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice'), (2, 'bob'), (3, 'public')", [])
      relid = relid(conn)

      checks = [
        {"authenticated", "alice"},
        {"anon", "carol"},
        {"authenticated", "bob"},
        {"anon", ""},
        {"authenticated", "alice"},
        {"authenticated", ""}
      ]

      claims = for {role, sub} <- checks, do: Jason.encode!(%{role: role, sub: sub})
      row_set = Jason.encode!(for id <- 1..3, do: %{i: id - 1, k: %{id: "#{id}"}})

      job =
        for {{{role, sub}, claim}, check} <- checks |> Enum.zip(claims) |> Enum.with_index(),
            do: {check, role, claim, sub}

      visible =
        Checks.run_checks(Process.get(:rls_pool), %{relid => [{row_set, 3}]}, %{relid => [{0, job}]})

      assert Map.new(visible, fn {check, idxs} -> {check, Enum.sort(Enum.to_list(idxs))} end) ==
               %{0 => [0], 1 => [2], 2 => [1], 3 => [2], 4 => [0]}
    end

    test "a policy reading request.jwt.claim.sub sees each subscriber's own sub",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, @sub_policy)
      alice = subscribe_as(conn, table, %{"sub" => "alice"})
      bob = subscribe_as(conn, table, %{"sub" => "bob"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice'), (2, 'bob'), (3, 'carol')", [])

      assert delivered(conn, table, slot_name) == Enum.sort([{1, alice}, {2, bob}])
    end

    test "an auth.uid() policy sees each subscriber's own user, and the same user shares a check whatever the other claims",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, "details = auth.uid()::text")
      alice = subscribe_as(conn, table, %{"sub" => @uid_a, "grp" => "g1"})
      alice_elsewhere = subscribe_as(conn, table, %{"sub" => @uid_a, "grp" => "g2"})
      bob = subscribe_as(conn, table, %{"sub" => @uid_b, "grp" => "g1"})
      _nobody = subscribe_as(conn, table, %{"grp" => "g1"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, $1), (2, $2), (3, 'x')", [@uid_a, @uid_b])

      assert checks(conn, table, slot_name) == 3
      assert delivered(conn, table, slot_name) == Enum.sort([{1, alice}, {1, alice_elsewhere}, {2, bob}])
    end

    test "policies Realtime can't analyse still get the claim settings",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(
        conn,
        "create or replace function public.claims_test_setting_sub() returns text language sql stable as $$ select current_setting('request.jwt.claim.sub', true) $$",
        []
      )

      Postgrex.query!(conn, "grant execute on function public.claims_test_setting_sub() to authenticated", [])
      policy(conn, "details = public.claims_test_setting_sub()")
      alice = subscribe_as(conn, table, %{"sub" => "alice"})
      _bob = subscribe_as(conn, table, %{"sub" => "bob"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice')", [])

      assert checks(conn, table, slot_name) == 2
      assert delivered(conn, table, slot_name) == [{1, alice}]
    end
  end

  describe "check_rls_batch" do
    test "probes the primary key index under RLS instead of scanning the table", %{conn: conn} do
      Postgrex.query!(conn, "create table public.big (id bigint primary key, owner text)", [])
      Postgrex.query!(conn, "insert into public.big select n, 'u' || (n % 10) from generate_series(1, 20000) n", [])
      Postgrex.query!(conn, "analyze public.big", [])
      Postgrex.query!(conn, "grant select on public.big to authenticated", [])
      Postgrex.query!(conn, "alter table public.big enable row level security", [])

      Postgrex.query!(
        conn,
        "create policy own on public.big for select to authenticated using (owner = current_setting('request.jwt.claims', true)::jsonb ->> 'sub')",
        []
      )

      row_sets = [Jason.encode!([%{i: 0, k: %{id: "13"}}, %{i: 1, k: %{id: "14"}}])]
      claims = [Jason.encode!(%{sub: "u3"}), Jason.encode!(%{sub: "u4"})]

      assert %{rows: rows} =
               Postgrex.query!(
                 conn,
                 "select check_idx, visible from realtime.check_rls_batch('public.big', $1, $2, $3, $4, $5, null)",
                 [row_sets, [0, 1], ["authenticated", "authenticated"], claims, [0, 0]]
               )

      assert Enum.sort(rows) == [[0, [0]], [1, [1]]]

      %{rows: [[name]]} =
        Postgrex.query!(conn, "select name from pg_prepared_statements where name like 'realtime_rls_%'", [])

      Postgrex.transaction(conn, fn tx ->
        Postgrex.query!(
          tx,
          "select set_config('role', 'authenticated', true), set_config('request.jwt.claims', '{\"sub\":\"u3\"}', true)",
          []
        )

        %{rows: [[plan]]} =
          Postgrex.query!(tx, ~s|explain (format json) execute "#{name}"('[{"i":0,"k":{"id":"13"}}]')|, [])

        plan = Jason.encode!(plan)
        assert plan =~ "Index Scan"
        refute plan =~ ~s("Seq Scan")
      end)
    end
  end

  describe "check calls on a pool of one connection, one call at a time" do
    setup %{conn: conn, tenant: tenant} do
      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice')", [])
      policy(conn, @sub_policy)
      %{rls_pool: rls_pool(tenant, 1)}
    end

    # Checks 0 to `n` - 1 for alice on the rows of `relid` with ids 1 to `rows`.
    defp check_on(rls_pool, relid, statement_timeout \\ 25_000, n \\ 1, rows \\ 1) do
      job = for check <- 0..(n - 1), do: {check, "authenticated", ~s({"sub":"alice"}), "alice"}
      row_set = for id <- 1..rows, do: %{i: id - 1, k: %{id: "#{id}"}}
      rls_pool = %{rls_pool | statement_timeout: statement_timeout}
      Checks.run_checks(rls_pool, %{relid => [{Jason.encode!(row_set), rows}]}, %{relid => [{0, job}]})
    end

    defp slow_policy(conn, seconds) do
      Postgrex.query!(
        conn,
        "create policy slow on public.test as restrictive for select to authenticated using (pg_sleep(#{seconds}) is not null)",
        []
      )
    end

    test "answer, and learn what they cost", %{conn: conn, rls_pool: rls_pool} do
      relid = relid(conn)

      assert check_on(rls_pool, relid) == %{0 => [0]}

      # What a call cost per subscriber and change sizes the next calls on the relation.
      assert Process.get({Sizing, :unit_us, relid}) > 0
    end

    test "a call that times out runs again in smaller calls, and what it cost sizes the next batch's",
         %{conn: conn, rls_pool: rls_pool} do
      slow_policy(conn, 0.005)
      relid = relid(conn)
      everyone = Map.new(0..299, &{&1, [0]})

      # 300 checks of 5 ms don't fit in one call of 500 ms.
      assert check_on(rls_pool, relid, 500, 300) == everyone
      assert Process.get({Sizing, :unit_us, relid}) >= 1_000

      log = capture_log(fn -> assert check_on(rls_pool, relid, 500, 300) == everyone end)
      refute log =~ "RlsCheckFailed"
    end

    test "a check of more changes than fit in a call gets every change its policy allows", %{
      conn: conn,
      rls_pool: rls_pool
    } do
      Postgrex.query!(
        conn,
        "insert into public.test (id, details) select n, case when n % 3 = 0 then 'bob' else 'alice' end from generate_series(2, 2500) n",
        []
      )

      assert %{0 => seen} = check_on(rls_pool, relid(conn), 25_000, 1, 2_500)
      assert Enum.sort(seen) == for(id <- 1..2_500, rem(id, 3) != 0, do: id - 1)
    end

    test "a check whose connection is lost runs again on another", %{conn: conn, rls_pool: rls_pool} do
      slow_policy(conn, 1)
      relid = relid(conn)
      %{rows: [[backend]]} = Postgrex.query!(rls_pool.pool, "select pg_backend_pid()", [])

      killer =
        Task.async(fn ->
          wait!(
            Postgrex.query!(conn, "select 1 from pg_stat_activity where pid = $1 and query ~ 'check_rls_batch'", [
              backend
            ]).num_rows == 1,
            timeout: 5_000,
            interval: 20
          )

          Postgrex.query!(conn, "select pg_terminate_backend($1)", [backend])
        end)

      assert check_on(rls_pool, relid) == %{0 => [0]}
      assert %{rows: [[true]]} = Task.await(killer)
      assert %{rows: [[other]]} = Postgrex.query!(rls_pool.pool, "select pg_backend_pid()", [])
      assert other != backend
    end

    test "a pool's calls run under a statement_timeout", %{conn: conn} do
      assert %{pool: ^conn, concurrency: 3, statement_timeout: 25_000} = Checks.pool(conn, 3, "tenant")
    end

    test "a table without a primary key fails the call closed", %{conn: conn, rls_pool: rls_pool} do
      Postgrex.query!(conn, "create table public.nopk (id int, details text)", [])
      relid = relid(conn, "public.nopk")

      {visible, log} = with_log(fn -> check_on(rls_pool, relid) end)

      assert visible == %{}
      assert log =~ "RlsCheckFailed"
      assert log =~ "has no primary key"
    end

    test "a table dropped before the call fails it closed", %{conn: conn, rls_pool: rls_pool} do
      Postgrex.query!(conn, "create table public.gone (id int primary key)", [])
      relid = relid(conn, "public.gone")
      Postgrex.query!(conn, "drop table public.gone", [])

      assert check_on(rls_pool, relid) == %{}
    end

    test "a call for one change that runs past its statement_timeout is cancelled, fails closed and leaves the connection's timeout as it was",
         %{conn: conn, rls_pool: rls_pool} do
      slow_policy(conn, 5)

      relid = relid(conn)
      timeout = fn -> Postgrex.query!(rls_pool.pool, "select current_setting('statement_timeout')", []).rows end
      timeout_before = timeout.()
      started = System.monotonic_time(:millisecond)

      test = self()

      # Only the events of this test's calls: the checks run in tasks it started.
      handler =
        attach_telemetry([:realtime, :postgres_changes, :undelivered], fn _ ->
          test in [self() | Process.get(:"$callers", [])]
        end)

      {visible, log} = with_log(fn -> check_on(rls_pool, relid, 200) end)

      assert visible == %{}
      assert System.monotonic_time(:millisecond) - started < 5_000
      assert log =~ "[error] RlsCheckFailed"
      assert log =~ "canceling statement due to statement timeout"
      assert_receive {^handler, %{count: 1}, %{reason: :rls_check_failed}}

      assert Process.get({Sizing, :unit_us, relid}) == 200_000
      assert timeout.() == timeout_before
    end
  end
end
