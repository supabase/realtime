defmodule Realtime.PostgresChanges.Authorizer.SubscribeTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Subscriptions

  @moduletag slot: false

  defp entries(table), do: :ets.select(table, [{{{:_, :_, :_}, :_}, [], [:"$_"]}])

  describe "subscribe" do
    test "keeps the subscription in the table and writes nothing to realtime.subscription", %{conn: conn, table: table} do
      {{:ok, [sub]}, id} = subscribe(conn, table, %{"event" => "*", "schema" => "public", "table" => "test"})

      assert %{id: ^id, role: "anon", filters: [], action_filter: "*", selected_columns: nil} = sub
      assert [{{^id, _relid, _shape}, ^sub}] = entries(table)
      assert_receive {:subscribed, {_, _}}
      assert %{rows: [[0]]} = Postgrex.query!(conn, "select count(*)::int from realtime.subscription", [])
    end

    test "normalizes filter and column order", %{conn: conn, table: table} do
      {{:ok, [sub]}, _id} =
        subscribe(conn, table, %{
          "schema" => "public",
          "table" => "test",
          "filter" => "id=gt.1,details=eq.a",
          "select" => ["id", "details"]
        })

      assert [%{"column_name" => "details"}, %{"column_name" => "id"}] = sub.filters
      assert sub.selected_columns == ["details", "id"]
    end

    test "rejects a filter on an unknown column and keeps nothing", %{conn: conn, table: table} do
      {result, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "test", "filter" => "nope=eq.1"})

      assert {:error, {:subscription_insert_failed, msg}} = result
      assert msg =~ "invalid column for filter nope"
      assert entries(table) == []
    end

    test "fails for a table outside the publication", %{conn: conn, table: table} do
      {result, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "missing"})
      assert {:error, {:subscription_insert_failed, _}} = result
    end
  end

  describe "subscribe hardening" do
    test "a like pattern ending in an escape character is rejected on subscribe", %{conn: conn, table: table} do
      {result, _id} =
        subscribe(conn, table, %{"schema" => "public", "table" => "test", "filter" => "details=like.a\\"})

      assert {:error, {:subscription_insert_failed, msg}} = result
      assert msg =~ "must not end with escape character"

      _id = subscribe_as(conn, table, %{"role" => "anon"}, %{"filter" => "details=like.a\\\\"})
    end

    test "a filter whose operator the column type doesn't have is rejected on subscribe",
         %{conn: conn, table: table} do
      Postgrex.query!(conn, "alter table public.test add column payload json, add column location point", [])
      Postgrex.query!(conn, "alter table public.test add column code varchar(10)", [])

      for filter <- ["payload=eq.{}", "payload=neq.{}", "location=eq.(1,2)", "location=lt.(1,2)"] do
        {result, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "test", "filter" => filter})

        assert {:error, {:subscription_insert_failed, msg}} = result, filter
        assert msg =~ "is not supported for column type", filter
      end

      assert entries(table) == []

      for filter <- ["payload=is.null", "code=eq.a", "code=in.(a,b)", "id=isdistinct.1"] do
        {{:ok, _}, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "test", "filter" => filter})
      end
    end

    test "a non-text role is rejected on subscribe", %{conn: conn, table: table} do
      {result, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "test"}, %{"role" => 10})
      assert {:error, {:subscription_insert_failed, msg}} = result
      assert msg =~ "claims role must be a string"
      assert entries(table) == []
    end

    test "subscribing again with claims that don't validate drops the earlier claims", %{conn: conn, table: table} do
      id = UUID.uuid1()

      {:ok, params} =
        Realtime.PostgresChanges.Subscriptions.parse_subscription_params(%{"schema" => "public", "table" => "test"})

      resubscribe = &Subscriptions.create_in_memory(conn, Integrations.publication(), [&1], table, self(), self())

      assert {:ok, [_]} = resubscribe.(%{id: id, claims: %{"role" => "authenticated"}, subscription_params: params})
      assert [{_, %{role: "authenticated"}}] = entries(table)

      assert {:error, {:subscription_insert_failed, _}} =
               resubscribe.(%{id: id, claims: %{"role" => 10}, subscription_params: params})

      assert entries(table) == []
    end

    test "subscribing again drops entries the new params no longer cover", %{conn: conn, table: table} do
      Postgrex.query!(conn, "create table public.other (id int primary key)", [])
      Postgrex.query!(conn, "grant select on public.other to anon", [])
      id = UUID.uuid1()
      bin_id = UUID.string_to_binary!(id)
      resubscribe = &Subscriptions.create_in_memory(conn, Integrations.publication(), [&1], table, self(), self())

      {:ok, params} = Subscriptions.parse_subscription_params(%{"schema" => "public", "table" => "other"})
      assert {:ok, [_]} = resubscribe.(%{id: id, claims: %{"role" => "anon"}, subscription_params: params})

      other = relid(conn, "public.other")
      version = Subscriptions.version(table)

      {:ok, params} = Subscriptions.parse_subscription_params(%{"schema" => "public", "table" => "test"})
      assert {:ok, [%{relid: test}]} = resubscribe.(%{id: id, claims: %{"role" => "anon"}, subscription_params: params})

      assert [{{^bin_id, ^test, _}, %{role: "anon"}}] = entries(table)
      assert test != other
      assert Subscriptions.version(table) != version
    end

    test "tenant roles can't call the new functions", %{conn: conn} do
      for role <- ["anon", "authenticated", "service_role"],
          signature <- [
            "realtime.cast_value(text, regtype)",
            "realtime.equal_values(regtype, text[], text[])",
            "realtime.decode_batch(jsonb, jsonb)",
            "realtime.check_rls_batch(regclass, text[], int[], text[], text[], int[], text[])",
            "realtime.check_subscription(regclass, jsonb, realtime.user_defined_filter[], text[])"
          ] do
        assert %{rows: [[false]]} =
                 Postgrex.query!(conn, "select has_function_privilege($1, $2, 'EXECUTE')", [role, signature]),
               "#{role} can execute #{signature}"
      end
    end
  end
end
