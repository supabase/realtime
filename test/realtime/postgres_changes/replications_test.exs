defmodule Realtime.PostgresChanges.ReplicationsTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Replications

  @moduletag slot: false

  @publication Integrations.publication()

  test "settle/3 holds a batch until its transactions are visible, with a catalog fingerprint that changes with the columns",
       %{
         conn: conn,
         tenant: tenant
       } do
    relids = [relid(conn)]
    {:ok, writer} = Realtime.Database.connect(tenant, "realtime_test_writer", :stop)
    xid = fn db -> Postgrex.query!(db, "select pg_current_xact_id()::xid::text::bigint", []).rows |> hd() |> hd() end
    me = self()

    task =
      Task.async(fn ->
        Postgrex.transaction(writer, fn tx ->
          send(me, {:xid, xid.(tx)})
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive {:xid, open}
    committed = xid.(conn)
    next = committed + 1_000

    assert {:ok, %{visible?: true, catalog: fingerprint, synchronous_standby: false}} =
             Replications.settle(conn, [committed], relids)

    assert {:ok, %{visible?: false}} = Replications.settle(conn, [committed, open], relids)
    assert {:ok, %{visible?: false}} = Replications.settle(conn, [next], relids)

    send(task.pid, :commit)
    Task.await(task)
    assert {:ok, %{visible?: true, catalog: ^fingerprint}} = Replications.settle(conn, [committed, open], relids)

    Postgrex.query!(conn, "alter table public.test add column fingerprint_probe int", [])
    assert {:ok, %{catalog: changed}} = Replications.settle(conn, [], relids)
    assert changed != fingerprint
  end

  describe "pgoutput_supported?/1" do
    @describetag pure: true

    test "accepts 15.3 and later, rejects 14 and the 15 minors without the relcache callback fix" do
      for version <- [130_020, 140_000, 140_008, 140_020, 150_000, 150_001, 150_002] do
        refute Replications.pgoutput_supported?(version), "#{version} should not be supported"
      end

      for version <- [150_003, 150_020, 160_000, 170_012, 180_000] do
        assert Replications.pgoutput_supported?(version), "#{version} should be supported"
      end
    end
  end

  describe "server_version_num/1" do
    test "returns the server's version number", %{conn: conn} do
      assert {:ok, version} = Replications.server_version_num(conn)
      assert version >= 140_000
    end
  end

  describe "authorize/5" do
    for {description, event, inserts} <- [
          {"slot empty", nil, []},
          {"slot has changes but subscriber does not match the INSERT", "UPDATE", ["hello"]},
          {"slot has changes but no subscribers", nil, ["hello", "hithere"]}
        ] do
      test "#{description}: returns no rows",
           %{conn: conn, table: table, slot_name: slot_name} do
        publication = publish_only_test_table(conn)
        event = unquote(event)

        if event,
          do:
            subscribe(conn, table, %{"event" => event, "schema" => "public", "table" => "test"}, %{"role" => "anon"},
              publication: publication
            )

        create_slot(conn, slot_name)

        for details <- unquote(inserts),
            do: Postgrex.query!(conn, "INSERT INTO public.test (details) VALUES ($1)", [details])

        assert {:ok, %Postgrex.Result{rows: []}} = list(conn, table, slot_name, publication: publication)
      end
    end

    @tag :requires_direct_connection
    test "reads relations once while the catalog stays the same and again after a grant changes it",
         %{conn: conn, table: table, slot_name: slot_name} do
      publication = subscribed_slot(conn, table, slot_name)

      insert_and_read = fn details ->
        Postgrex.query!(conn, "INSERT INTO public.test (details) VALUES ($1)", [details])

        {:ok, %Postgrex.Result{rows: [[_, _, _, _, record | _]]}} =
          list(conn, table, slot_name, publication: publication)

        record |> Jason.decode!() |> Map.keys() |> Enum.sort()
      end

      relation_reads = fn ->
        %{rows: rows} =
          Postgrex.query!(
            conn,
            "SELECT generic_plans + custom_plans FROM pg_prepared_statements WHERE name = 'realtime_authorize_relations'",
            []
          )

        rows
      end

      assert ["binary_data", "details", "id"] = insert_and_read.("one")
      assert ["binary_data", "details", "id"] = insert_and_read.("two")
      assert [[1]] = relation_reads.()

      Postgrex.query!(conn, "REVOKE SELECT ON public.test FROM anon", [])
      Postgrex.query!(conn, "GRANT SELECT (id) ON public.test TO anon", [])

      assert ["id"] = insert_and_read.("three")
      assert [[2]] = relation_reads.()
    end
  end

  describe "decode/2" do
    defp inserted_ids({:ok, %Postgrex.Result{rows: rows}}),
      do: for(["INSERT", _, _, _, record | _] <- rows, do: Jason.decode!(record)["id"])

    @tag pure: true
    test "the decode process starts with a heap of about the size of what it decodes, counted in words" do
      word = :erlang.system_info(:wordsize)
      change = fn action, relid -> <<action, relid::32, "N", :binary.copy("x", 1018)::binary>> end
      subscribed = for _ <- 1..400, do: change.(?I, 1)
      others = for action <- [?I, ?U, ?D], _ <- 1..400, do: change.(action, 2)
      relation = <<"R", 2::32, "public", 0, "other", 0, "d", 0::16>>

      assert Replications.decode_heap_words(subscribed ++ others, MapSet.new([1])) == div(400 * 1024, word)
      assert Replications.decode_heap_words(others, MapSet.new([1])) == 0

      assert Replications.decode_heap_words([relation | subscribed], MapSet.new([1])) ==
               div(400 * 1024 + byte_size(relation), word)
    end

    test "the decode heap is sized from the changes to subscribed tables a real read returns",
         %{conn: conn, table: table, slot_name: slot_name} do
      Postgrex.query!(conn, "CREATE TABLE IF NOT EXISTS public.heap_other (id int PRIMARY KEY, payload text)", [])
      publication = subscribed_slot(conn, table, slot_name)
      Postgrex.query!(conn, "ALTER PUBLICATION #{publication} ADD TABLE public.heap_other", [])

      Postgrex.query!(
        conn,
        "INSERT INTO public.heap_other SELECT n, repeat('x', 4000) FROM generate_series(1, 50) n",
        []
      )

      Postgrex.query!(conn, "INSERT INTO public.test (id, details) VALUES (1, 'a')", [])

      messages = peek(conn, slot_name, publication)
      relid = relid(conn)
      all_bytes = Enum.sum_by(messages, &byte_size/1)
      sized = Replications.decode_heap_words(messages, MapSet.new([relid])) * :erlang.system_info(:wordsize)

      assert all_bytes > 50 * 4000
      assert sized < 1_000
      assert [{_json, %{relid: ^relid}}] = Realtime.PostgresChanges.Pgoutput.decode(messages, MapSet.new([relid]))
      assert inserted_ids(list(conn, table, slot_name, publication: publication)) == [1]
    end
  end

  describe "authorize/5 for schemas and tables with special characters" do
    defp run_authorize(conn, subscriptions, schema, table) do
      pub = @publication
      slot = "lc_#{:rand.uniform(9_999_999)}"

      # quote identifiers
      %{rows: [[quoted_schema, qualified]]} =
        Postgrex.query!(
          conn,
          "SELECT format('%I', $1::text), format('%I.%I', $1::text, $2::text)",
          [schema, table]
        )

      Postgrex.query!(conn, "CREATE SCHEMA IF NOT EXISTS #{quoted_schema}", [])
      Postgrex.query!(conn, "DROP TABLE IF EXISTS #{qualified}", [])
      Postgrex.query!(conn, "CREATE TABLE #{qualified} (name text PRIMARY KEY)", [])
      Postgrex.query!(conn, "GRANT ALL ON TABLE #{qualified} TO anon", [])
      Postgrex.query!(conn, "GRANT ALL ON TABLE #{qualified} TO authenticated", [])

      create_slot(conn, slot)

      assert {{:ok, _}, _} =
               subscribe(conn, subscriptions, %{"schema" => schema, "table" => table}, %{"role" => "anon"},
                 publication: pub
               )

      Postgrex.query!(conn, "INSERT INTO #{qualified} VALUES ('authorize_test')", [])

      try do
        list(conn, subscriptions, slot, publication: pub)
      after
        drop_replication_slot(conn, slot)
        Postgrex.query(conn, "DROP TABLE IF EXISTS #{qualified}", [])

        if schema != "public",
          do: Postgrex.query(conn, "DROP SCHEMA IF EXISTS #{quoted_schema} CASCADE", [])
      end
    end

    defp insert_row_for({:ok, %Postgrex.Result{rows: rows}}, expected_table) do
      Enum.any?(rows, fn
        ["INSERT", _schema, ^expected_table, _cols, record | _] ->
          Jason.decode!(record) == %{"name" => "authorize_test"}

        _ ->
          false
      end)
    end

    for {description, schema, table} <- [
          {"dot", "public", "my.table"},
          {"backslash and emoji", "public", "my\\table 🟠"},
          {"schema and table with quotes and spaces", ~s|test "schema|, ~s|test " with 'quotes'|}
        ] do
      test description, %{conn: conn, table: subscriptions} do
        result = run_authorize(conn, subscriptions, unquote(schema), unquote(table))
        assert insert_row_for(result, unquote(table))
      end
    end
  end

  # The sentinel's count is every change the publication covers in the slot, and the
  # shared test publication is FOR ALL TABLES. Multigres writes its own heartbeat table every
  # second, so with that publication a heartbeat landing between creating the slot and draining
  # it shows up in the count. Publishing only public.test keeps the count to the test's writes.
  defp publish_only_test_table(conn) do
    publication = "authorize_test"
    Postgrex.query!(conn, "CREATE PUBLICATION #{publication} FOR TABLE public.test", [])
    publication
  end

  # A slot whose reads see public.test alone, with an anon subscription to every change of it.
  defp subscribed_slot(conn, table, slot_name) do
    publication = publish_only_test_table(conn)
    params = %{"event" => "*", "schema" => "public", "table" => "test"}
    {{:ok, _}, _id} = subscribe(conn, table, params, %{"role" => "anon"}, publication: publication)
    create_slot(conn, slot_name)
    publication
  end
end
