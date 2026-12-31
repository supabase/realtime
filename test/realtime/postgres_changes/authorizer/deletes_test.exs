defmodule Realtime.PostgresChanges.Authorizer.DeletesTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  defp deletes(conn, table, slot_name) do
    for ["DELETE", _, _, _, _, old_record, _, ids, errors] <- rows(conn, table, slot_name),
        do: {Map.delete(Jason.decode!(old_record), "binary_data"), Enum.sort(ids), errors}
  end

  defp insert_and_delete(conn) do
    Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice'), (2, 'bob')", [])
    Postgrex.query!(conn, "delete from public.test", [])
  end

  for identity <- ["default", "full"] do
    describe "deletes on a table with replica identity #{identity}" do
      setup %{conn: conn} do
        Postgrex.query!(conn, "alter table public.test replica identity #{unquote(identity)}", [])
        :ok
      end

      test "under RLS go to every subscriber, whatever their policies, with only the primary key",
           %{conn: conn, table: table, slot_name: slot_name} do
        policy(conn)
        ids = for sub <- ["alice", "bob"], do: subscribe_as(conn, table, %{"sub" => sub})
        admin = subscribe_as(conn, table, %{"role" => "service_role"})
        insert_and_delete(conn)

        deletes = deletes(conn, table, slot_name)
        assert deletes |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == [%{"id" => 1}, %{"id" => 2}]

        for id <- [1, 2] do
          assert Enum.sort(for({%{"id" => ^id}, ids, []} <- deletes, sub <- ids, do: sub)) == Enum.sort([admin | ids])
        end
      end

      test "under RLS keep to the subscription's filters", %{conn: conn, table: table, slot_name: slot_name} do
        policy(conn)
        bob = subscribe_as(conn, table, %{"sub" => "bob"}, %{"filter" => "id=eq.1"})
        insert_and_delete(conn)

        assert deletes(conn, table, slot_name) == [{%{"id" => 1}, [bob], []}]
      end
    end
  end

  test "without RLS, replica identity full carries the whole old row",
       %{conn: conn, table: table, slot_name: slot_name} do
    Postgrex.query!(conn, "alter table public.test replica identity full", [])
    anon = subscribe_as(conn, table, %{"role" => "anon"})
    insert_and_delete(conn)

    assert deletes(conn, table, slot_name) == [
             {%{"id" => 1, "details" => "alice"}, [anon], []},
             {%{"id" => 2, "details" => "bob"}, [anon], []}
           ]
  end
end
