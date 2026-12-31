defmodule Realtime.PostgresChanges.PgoutputTest do
  use Realtime.DataCase, async: true

  alias Realtime.PostgresChanges.Pgoutput
  alias Realtime.Database

  setup ctx do
    if ctx[:pure], do: :ok, else: setup_tables()
  end

  defp setup_tables do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, conn} = Database.connect(tenant, "realtime_rls", :stop)

    suffix = System.unique_integer([:positive])
    table = "pgoutput_#{suffix}"
    publication = "pgoutput_pub_#{suffix}"
    slot = "pgoutput_slot_#{suffix}"

    Postgrex.query!(
      conn,
      """
      CREATE TABLE public.#{table} (
        id int PRIMARY KEY, body text, data bytea, flag boolean, amount numeric(10, 2), big text
      )
      """,
      []
    )

    Postgrex.query!(conn, "ALTER TABLE public.#{table} ALTER COLUMN big SET STORAGE EXTERNAL", [])
    Postgrex.query!(conn, "CREATE PUBLICATION #{publication} FOR TABLE public.#{table}", [])
    create_replication_slot(conn, slot, plugin: "pgoutput")

    on_exit(fn ->
      {:ok, cleanup} = Database.connect(tenant, "realtime_test_cleanup", :stop)
      Postgrex.query(cleanup, "DROP PUBLICATION IF EXISTS #{publication}", [])
      Postgrex.query(cleanup, "DROP TABLE IF EXISTS public.#{table}", [])
    end)

    %{conn: conn, table: table, publication: publication, slot: slot}
  end

  defp messages(conn, slot, publication) do
    %{rows: rows} =
      Postgrex.query!(
        conn,
        "SELECT data FROM pg_logical_slot_get_binary_changes($1, null, null, 'proto_version', '1', 'publication_names', $2)",
        [slot, publication]
      )

    Enum.map(rows, &hd/1)
  end

  defp read(conn, slot, publication), do: conn |> messages(slot, publication) |> decode()

  defp relids(messages), do: MapSet.new(for <<"R", relid::32, _::binary>> <- messages, do: relid)

  defp decode(messages) do
    for {json, _meta} <- Pgoutput.decode(messages, relids(messages)), do: Jason.decode!(Jason.encode!(json))
  end

  defp values(columns), do: Map.new(columns, &{&1["name"], &1["value"]})

  test "insert, update, key change and delete", %{conn: conn, table: table, publication: publication, slot: slot} do
    Postgrex.query!(
      conn,
      "INSERT INTO public.#{table} (id, body, data, flag, amount) VALUES (1, 'hello', '\\x0102', true, 1.50)",
      []
    )

    Postgrex.query!(conn, "UPDATE public.#{table} SET body = 'world'", [])
    Postgrex.query!(conn, "UPDATE public.#{table} SET id = 2", [])
    Postgrex.query!(conn, "DELETE FROM public.#{table}", [])

    assert [insert, update, key_change, delete] = read(conn, slot, publication)

    assert %{"action" => "I", "schema" => "public", "table" => ^table, "relid" => relid, "timestamp" => ts} = insert
    assert is_integer(relid)
    assert {:ok, _, 0} = DateTime.from_iso8601(ts)
    refute Map.has_key?(insert, "identity")

    assert values(insert["columns"]) == %{
             "id" => "1",
             "body" => "hello",
             "data" => "0102",
             "flag" => "t",
             "amount" => "1.50",
             "big" => nil
           }

    assert Enum.map(insert["columns"], & &1["typeoid"]) == [23, 25, 17, 16, 1700, 25]

    assert %{"action" => "U", "identity" => [%{"name" => "id", "value" => "1"}]} = update
    assert values(update["columns"])["body"] == "world"

    assert %{"action" => "U", "identity" => [%{"name" => "id", "value" => "1"}]} = key_change
    assert values(key_change["columns"])["id"] == "2"

    assert %{"action" => "D", "identity" => [%{"name" => "id", "value" => "2"}]} = delete
    refute Map.has_key?(delete, "columns")
  end

  test "replica identity full sends the whole old row", %{
    conn: conn,
    table: table,
    publication: publication,
    slot: slot
  } do
    Postgrex.query!(conn, "ALTER TABLE public.#{table} REPLICA IDENTITY FULL", [])
    Postgrex.query!(conn, "INSERT INTO public.#{table} (id, body) VALUES (1, 'hello')", [])
    Postgrex.query!(conn, "UPDATE public.#{table} SET body = 'world'", [])

    assert [_insert, update] = read(conn, slot, publication)
    assert values(update["identity"]) |> Map.take(["id", "body"]) == %{"id" => "1", "body" => "hello"}
  end

  test "unchanged TOAST values are left out", %{conn: conn, table: table, publication: publication, slot: slot} do
    Postgrex.query!(conn, "INSERT INTO public.#{table} (id, big) VALUES (1, repeat('x', 10000))", [])
    Postgrex.query!(conn, "UPDATE public.#{table} SET body = 'touched'", [])

    assert [insert, update] = read(conn, slot, publication)
    assert byte_size(values(insert["columns"])["big"]) == 10_000
    refute Map.has_key?(values(update["columns"]), "big")
  end

  test "names that need quoting come through as they are", %{conn: conn, slot: slot} do
    Postgrex.query!(conn, ~s|CREATE SCHEMA IF NOT EXISTS "my schema"|, [])
    Postgrex.query!(conn, ~s|CREATE TABLE "my schema"."my,table 🟠" ("we.ird col" int PRIMARY KEY)|, [])
    Postgrex.query!(conn, ~s|CREATE PUBLICATION "odd pub" FOR TABLE "my schema"."my,table 🟠"|, [])
    Postgrex.query!(conn, ~s|INSERT INTO "my schema"."my,table 🟠" VALUES (7)|, [])

    assert [change] = read(conn, slot, ~s|"odd pub"|)

    assert %{"schema" => "my schema", "table" => "my,table 🟠", "columns" => [%{"name" => "we.ird col", "value" => "7"}]} =
             change
  end

  test "a row of a table without columns has an empty column list", %{conn: conn, table: table, slot: slot} do
    Postgrex.query!(conn, "CREATE TABLE public.#{table}_empty ()", [])
    Postgrex.query!(conn, "CREATE PUBLICATION #{table}_empty_pub FOR TABLE public.#{table}_empty", [])
    Postgrex.query!(conn, "INSERT INTO public.#{table}_empty DEFAULT VALUES", [])

    assert [%{"action" => "I", "columns" => []}] = read(conn, slot, "#{table}_empty_pub")
  end

  @tag pure: true
  test "a change without its relation raises" do
    assert_raise ArgumentError, ~r/relation 42/, fn ->
      Pgoutput.decode([<<"I", 42::32, "N", 0::16>>], MapSet.new([42]))
    end
  end
end
