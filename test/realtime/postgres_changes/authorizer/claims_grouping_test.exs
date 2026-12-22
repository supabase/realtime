defmodule Realtime.PostgresChanges.Authorizer.ClaimsGroupingTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  describe "grouping by the claims policies read" do
    test "users with the same group claim share one check, users with another get their own, and each gets only their rows",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, "details = current_setting('request.jwt.claims', true)::jsonb ->> 'grp'")
      alice = subscribe_as(conn, table, %{"sub" => "alice", "grp" => "g1"})
      bob = subscribe_as(conn, table, %{"sub" => "bob", "grp" => "g1"})
      carol = subscribe_as(conn, table, %{"sub" => "carol", "grp" => "g2"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'g1'), (2, 'g3')", [])

      assert Enum.sort_by(checked_claims(conn, table, slot_name), & &1["grp"]) == [
               %{"role" => "authenticated", "grp" => "g1"},
               %{"role" => "authenticated", "grp" => "g2"}
             ]

      assert delivered(conn, table, slot_name) == Enum.sort([{1, alice}, {1, bob}])

      Postgrex.query!(conn, "insert into public.test (id, details) values (3, 'g2')", [])
      assert delivered(conn, table, slot_name) == [{3, carol}]
    end

    test "a policy reading a claim it can't name is checked under the whole claims and sees that claim",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(
        conn,
        "details = 'gold' and current_setting('request.jwt.claims', true)::jsonb @> '{\"tier\": \"gold\"}' and details = current_setting('request.jwt.claims', true)::jsonb ->> 'tier'"
      )

      gold = %{"role" => "authenticated", "sub" => "alice", "grp" => "g1", "tier" => "gold"}
      alice = subscribe_as(conn, table, gold)
      _bob = subscribe_as(conn, table, %{"sub" => "bob", "grp" => "g1", "tier" => "silver"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'gold')", [])

      assert gold in checked_claims(conn, table, slot_name)
      assert delivered(conn, table, slot_name) == [{1, alice}]
    end

    test "a policy reading a table whose own policy reads sub keeps users with the same group apart",
         %{conn: conn, table: table, slot_name: slot_name} do
      for sql <- [
            "drop table if exists public.claims_members cascade",
            "create table public.claims_members (sub text not null, grp text not null)",
            "grant select on public.claims_members to authenticated",
            "alter table public.claims_members enable row level security",
            "create policy own on public.claims_members for select to authenticated using (sub = current_setting('request.jwt.claims', true)::jsonb ->> 'sub')",
            "insert into public.claims_members values ('alice', 'g1')"
          ],
          do: Postgrex.query!(conn, sql, [])

      policy(conn, "exists (select 1 from public.claims_members m where m.grp = test.details)")
      alice = subscribe_as(conn, table, %{"sub" => "alice", "grp" => "g1"})
      _bob = subscribe_as(conn, table, %{"sub" => "bob", "grp" => "g1"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'g1')", [])

      assert checks(conn, table, slot_name) == 2
      assert delivered(conn, table, slot_name) == [{1, alice}]
    end

    test "a policy changed between batches regroups its subscribers on the next batch",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, "details = current_setting('request.jwt.claims', true)::jsonb ->> 'grp'")
      alice = subscribe_as(conn, table, %{"sub" => "alice", "grp" => "g1"})
      bob = subscribe_as(conn, table, %{"sub" => "bob", "grp" => "g1"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'g1')", [])
      assert delivered(conn, table, slot_name) == Enum.sort([{1, alice}, {1, bob}])

      Postgrex.query!(
        conn,
        "alter policy claims_test on public.test using (details = current_setting('request.jwt.claims', true)::jsonb ->> 'sub')",
        []
      )

      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 'alice')", [])
      assert delivered(conn, table, slot_name) == [{2, alice}]
    end
  end
end
