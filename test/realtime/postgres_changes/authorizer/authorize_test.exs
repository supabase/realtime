defmodule Realtime.PostgresChanges.Authorizer.AuthorizeTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  describe "authorize with subscriptions held in Realtime" do
    test "insert, update and delete reach a subscriber without RLS", %{conn: conn, table: table, slot_name: slot_name} do
      {{:ok, _}, id} = subscribe(conn, table, %{"event" => "*", "schema" => "public", "table" => "test"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])
      Postgrex.query!(conn, "update public.test set details = 'b' where id = 1", [])
      Postgrex.query!(conn, "delete from public.test where id = 1", [])

      assert [insert, update, delete] = rows(conn, table, slot_name)

      assert ["INSERT", "public", "test", columns, record, "{}", ts, [^id], []] = insert

      assert Jason.decode!(columns) == [
               %{"name" => "id", "type" => "int4"},
               %{"name" => "details", "type" => "text"},
               %{"name" => "binary_data", "type" => "bytea"}
             ]

      assert Jason.decode!(record) == %{"id" => 1, "details" => "a", "binary_data" => nil}
      assert ts =~ ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/

      assert ["UPDATE", _, _, _, record, old_record, _, [^id], []] = update
      assert Jason.decode!(record) == %{"id" => 1, "details" => "b", "binary_data" => nil}
      assert Jason.decode!(old_record) == %{"id" => 1}

      assert ["DELETE", _, _, _, "{}", old_record, _, [^id], []] = delete
      assert Jason.decode!(old_record) == %{"id" => 1}
    end

    test "RLS decides per user, from the row as it is now", %{conn: conn, table: table, slot_name: slot_name} do
      policy(conn)

      alice = "00000000-0000-0000-0000-00000000000a"
      bob = "00000000-0000-0000-0000-00000000000b"
      alice_id = subscribe_as(conn, table, %{"sub" => alice})
      bob_id = subscribe_as(conn, table, %{"sub" => bob})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, $1), (2, $2), (3, 'nobody')", [
        alice,
        bob
      ])

      assert [
               ["INSERT", _, _, _, r1, _, _, [^alice_id], []],
               ["INSERT", _, _, _, r2, _, _, [^bob_id], []]
             ] = rows(conn, table, slot_name)

      assert %{"id" => 1} = Jason.decode!(r1)
      assert %{"id" => 2} = Jason.decode!(r2)

      assert %{rows: [[nil]]} = Postgrex.query!(conn, "select nullif(current_setting('role'), 'none')", [])
    end

    test "filters compare the decoded values", %{conn: conn, table: table, slot_name: slot_name} do
      match = subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "details=eq.yes"})

      _miss = subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "details=eq.no"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'yes')", [])

      assert [["INSERT", _, _, _, _, _, _, [^match], []]] = rows(conn, table, slot_name)
    end

    test "action filters and selected columns split the rows", %{conn: conn, table: table, slot_name: slot_name} do
      {{:ok, _}, all} = subscribe(conn, table, %{"event" => "*", "schema" => "public", "table" => "test"})
      {{:ok, _}, _updates} = subscribe(conn, table, %{"event" => "UPDATE", "schema" => "public", "table" => "test"})

      {{:ok, _}, details} =
        subscribe(conn, table, %{
          "event" => "INSERT",
          "schema" => "public",
          "table" => "test",
          "select" => ["details"]
        })

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])

      assert [
               [_, _, _, _, record_all, _, _, [^all], []],
               [_, _, _, columns, record_details, _, _, [^details], []]
             ] =
               rows(conn, table, slot_name)

      assert Jason.decode!(record_all) == %{"id" => 1, "details" => "a", "binary_data" => nil}
      assert Jason.decode!(record_details) == %{"id" => 1, "details" => "a"}
      assert Jason.decode!(columns) == [%{"name" => "id", "type" => "int4"}, %{"name" => "details", "type" => "text"}]
    end

    test "a table without a primary key gets error 400", %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "create table public.nopk (details text)", [])
      Postgrex.query!(conn, "grant all on public.nopk to anon", [])
      {{:ok, _}, id} = subscribe(conn, table, %{"schema" => "public", "table" => "nopk"})

      Postgrex.query!(conn, "insert into public.nopk values ('a')", [])

      assert [
               [
                 "INSERT",
                 "public",
                 "nopk",
                 "[]",
                 "{}",
                 "{}",
                 nil,
                 [^id],
                 ["Error 400: Bad Request, no primary key"]
               ]
             ] =
               rows(conn, table, slot_name)
    end

    test "column privileges hide columns", %{conn: conn, table: table, slot_name: slot_name} do
      id = subscribe_as(conn, table, %{"role" => "anon"})
      Postgrex.query!(conn, "revoke select on public.test from anon", [])
      Postgrex.query!(conn, "grant select (id, details) on public.test to anon", [])

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])

      assert [["INSERT", _, _, columns, record, _, _, [^id], []]] = rows(conn, table, slot_name)
      assert Jason.decode!(record) == %{"id" => 1, "details" => "a"}
      assert length(Jason.decode!(columns)) == 2
    end

    test "a record over max_record_bytes keeps only short values and reports 413",
         %{conn: conn, table: table, slot_name: slot_name} do
      id = subscribe_as(conn, table, %{"role" => "anon"})
      long = String.duplicate("x", 200)

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, $1)", [long])

      assert [[_, _, _, _, record, _, _, [^id], ["Error 413: Payload Too Large"]]] =
               rows(conn, table, slot_name, max_record_bytes: 100)

      assert Jason.decode!(record) == %{"id" => 1}
    end

    test "numeric values keep their digits", %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "create table public.nums (id int primary key, n numeric)", [])
      Postgrex.query!(conn, "grant all on public.nums to anon", [])
      {{:ok, _}, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "nums"})

      Postgrex.query!(conn, "insert into public.nums values (1, 12345678901234567890.10)", [])

      assert [[_, _, _, _, record, _, _, _, []]] = rows(conn, table, slot_name)
      assert record =~ "12345678901234567890.10"
    end
  end
end
