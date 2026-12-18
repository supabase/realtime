defmodule Realtime.PostgresChanges.Authorizer.HardeningTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Subscriptions

  describe "hardening" do
    test "a filter its column's new type can't read loses its own table's changes only",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "create table public.other (id int primary key)", [])
      Postgrex.query!(conn, "grant select on public.other to anon", [])
      id = subscribe_as(conn, table, %{"role" => "anon"})
      other_id = subscribe_as(conn, table, %{"role" => "anon"}, %{"table" => "other"})
      bad_id = subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "details=eq.a"})

      # The filter's value was valid for the column when the subscription was made.
      Postgrex.query!(conn, "alter table public.test alter column details type int using 0", [])
      Postgrex.query!(conn, "insert into public.other values (7)", [])
      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 1)", [])
      Postgrex.query!(conn, "insert into public.other values (8)", [])

      test = self()
      handler = attach_telemetry([:realtime, :postgres_changes, :undelivered], fn _ -> self() == test end)

      {delivered, log} = ExUnit.CaptureLog.with_log(fn -> delivered(conn, table, slot_name) end)
      assert delivered == [{7, other_id}, {8, other_id}]
      assert log =~ "[error] DecodeBatchFailed: 1 changes not delivered: invalid input syntax for type integer"
      assert_received {^handler, %{count: 1}, %{reason: :decode_failed}}
      refute_received {^handler, _, _}
      assert_slot_alive(conn, slot_name)

      Subscriptions.delete_in_memory(table, [bad_id])
      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 2)", [])
      assert delivered(conn, table, slot_name) == [{2, id}]
    end

    test "a json value jsonb can't hold is delivered as a string, with the rest of the batch",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "alter table public.test add column payload json", [])
      subscribe_as(conn, table, %{"role" => "anon"})

      Postgrex.query!(
        conn,
        ~S|insert into public.test (id, payload) values (1, '{"a": "\u0000"}'), (2, '{"a": 1}')|,
        []
      )

      assert [first, second] = for([_, _, _, _, record | _] <- rows(conn, table, slot_name), do: Jason.decode!(record))
      assert first["payload"] == ~S|{"a": "\u0000"}|
      assert second["payload"] == %{"a" => 1}
    end

    test "a bulk write to a table with many filters is decoded in several calls, each change passing its own filters",
         %{conn: conn, table: table, slot_name: slot_name} do
      ids =
        for n <- 1..60,
            do: {n, subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "id=in.(#{n},#{n + 5000})"})}

      decode_calls = fn ->
        %{rows: rows} =
          Postgrex.query!(
            conn,
            "select generic_plans + custom_plans from pg_prepared_statements where name = 'realtime_decode_batch'",
            []
          )

        rows
      end

      Postgrex.query!(conn, "insert into public.test (id) select generate_series(1, 6000)", [])

      assert delivered(conn, table, slot_name) == Enum.sort(ids ++ for({n, id} <- ids, do: {n + 5000, id}))
      # 6,000 changes against 60 filters are 360,000 comparisons.
      assert decode_calls.() == [[2]]
    end

    test "an is.null filter on a json column doesn't break the batch for the table's other subscribers",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "alter table public.test add column payload json", [])
      everyone = subscribe_as(conn, table, %{"role" => "anon"})

      no_payload = subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "payload=is.null"})

      Postgrex.query!(conn, ~s|insert into public.test (id, payload) values (1, null), (2, '{"a": 1}')|, [])

      assert delivered(conn, table, slot_name) == Enum.sort([{1, everyone}, {1, no_payload}, {2, everyone}])
    end
  end

  describe "hardening, in RLS checks" do
    test "a policy that raises fails closed for its own users, others still receive",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(
        conn,
        "1 / (case when current_setting('request.jwt.claims', true)::jsonb ->> 'sub' = 'bad' then 0 else 1 end) = 1"
      )

      good = subscribe_as(conn, table, %{"sub" => "good"})
      _bad = subscribe_as(conn, table, %{"sub" => "bad"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])

      assert [["INSERT", _, _, _, _, _, _, [^good], []]] = rows(conn, table, slot_name)
      assert_slot_alive(conn, slot_name)
    end

    test "a policy naming the claim setting in another case doesn't share one user's checks with others",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, "details = current_setting('request.jwt.claim.SUB', true)")
      alice = subscribe_as(conn, table, %{"sub" => "alice"})
      bob = subscribe_as(conn, table, %{"sub" => "bob"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice'), (2, 'bob')", [])

      assert delivered(conn, table, slot_name) == Enum.sort([{1, alice}, {2, bob}])
    end

    test "RLS on a bytea primary key checks the row the change was for",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "create table public.blobs (k bytea primary key, owner text)", [])
      Postgrex.query!(conn, "grant select on public.blobs to authenticated", [])
      Postgrex.query!(conn, "alter table public.blobs enable row level security", [])

      Postgrex.query!(
        conn,
        "create policy own on public.blobs for select to authenticated using (owner = current_setting('request.jwt.claims', true)::jsonb ->> 'sub')",
        []
      )

      victim = "00000000-0000-0000-0000-00000000000a"
      attacker = "00000000-0000-0000-0000-00000000000b"

      subscribe_as(conn, table, %{"sub" => attacker}, %{"table" => "blobs"})

      # The attacker owns the row whose key is the ASCII text of the victim's key in hex.
      Postgrex.query!(conn, "insert into public.blobs values ('deadbeef'::bytea, $1)", [attacker])
      assert [["INSERT", "public", "blobs", _, _, _, _, [_], []]] = rows(conn, table, slot_name)

      Postgrex.query!(conn, "insert into public.blobs values ('\\xdeadbeef'::bytea, $1)", [victim])
      assert [] = rows(conn, table, slot_name)
    end
  end

  describe "hardening, on the RLS pool" do
    test "users whose filters pick different changes are checked against their own changes",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn, "details <> 'hidden-' || (current_setting('request.jwt.claims', true)::jsonb ->> 'sub')")

      alice = %{"sub" => "alice"}
      bob = %{"sub" => "bob"}

      alice_a = subscribe_as(conn, table, alice, %{"filter" => "details=eq.a"})
      alice_hidden = subscribe_as(conn, table, alice, %{"filter" => "details=eq.hidden-alice"})
      bob_b = subscribe_as(conn, table, bob, %{"filter" => "details=eq.b"})
      bob_hidden = subscribe_as(conn, table, bob, %{"filter" => "details=eq.hidden-alice"})

      Postgrex.query!(
        conn,
        "insert into public.test (id, details) values (1, 'a'), (2, 'b'), (3, 'hidden-alice')",
        []
      )

      delivered = delivered(conn, table, slot_name)

      assert delivered == Enum.sort([{1, alice_a}, {2, bob_b}, {3, bob_hidden}])
      refute Enum.any?(delivered, fn {_, id} -> id == alice_hidden end)
    end

    test "checks asking about different changes share a call and each gets its own answer",
         %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn)

      ids =
        for n <- 1..12 do
          subscribe_as(conn, table, %{"sub" => "user-#{n}"}, %{"filter" => "id=eq.#{rem(n - 1, 3) + 1}"})
        end

      Postgrex.query!(
        conn,
        "insert into public.test (id, details) select n, 'user-' || n from generate_series(1, 3) n",
        []
      )

      assert delivered(conn, table, slot_name) == Enum.sort(Enum.zip(1..3, Enum.take(ids, 3)))
    end
  end
end
