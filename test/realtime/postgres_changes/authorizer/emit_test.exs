defmodule Realtime.PostgresChanges.Authorizer.EmitTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Authorizer.Delivery
  alias Realtime.PostgresChanges.Subscriptions

  # An emit that sends the test what `row` makes of each row it gets, by default the record's id.
  defp emit_to(test, row \\ fn [_, _, _, _, record | _] -> Jason.decode!(record)["id"] end) do
    fn %Postgrex.Result{rows: rows}, _nodes ->
      send(test, {:emitted, Enum.map(rows, row)})
      length(rows)
    end
  end

  describe "authorize with :emit" do
    setup %{conn: conn} do
      policy(conn)
      :ok
    end

    test "an emission carries the node each of its subscription ids subscribed from",
         %{conn: conn, table: table, slot_name: slot_name} do
      test = self()
      id = subscribe_as(conn, table, %{"sub" => "user-1"})
      emit = fn %Postgrex.Result{rows: rows}, nodes -> send(test, {:emitted, rows, nodes}) && length(rows) end
      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'user-1')", [])

      assert {:ok, task} = list(conn, table, slot_name, emit: emit)
      Delivery.await_emission(task, nil)
      assert_received {:emitted, [[_, _, _, _, _, _, _, [^id], []]], nodes}
      assert nodes == %{id => node()}
    end

    test "a batch returns while its emission is still going out, and the next waits for it before its own",
         %{conn: conn, table: table, slot_name: slot_name} do
      test = self()
      subscribe_as(conn, table, %{"sub" => "user-1"})
      free = emit_to(test)

      held = fn result, nodes ->
        send(test, {:emitting, self()})
        receive do: (:release -> :ok)
        free.(result, nodes)
      end

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'user-1')", [])
      assert {:ok, %Task{} = running} = list(conn, table, slot_name, emit: held)
      assert_receive {:emitting, emitter}
      refute_received {:emitted, _}

      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 'user-1')", [])
      spawn(fn -> Process.sleep(200) && send(emitter, :release) end)
      assert {:ok, %Task{} = still} = list(conn, table, slot_name, emit: free, previous: running)
      assert still != running
      Delivery.await_emission(still, nil)

      assert_received {:emitted, first}
      assert_received {:emitted, second}
      assert {first, second} == {[1], [2]}
    end

    test "between batches, joins, leaves and relation changes reach the next batch",
         %{conn: conn, table: table, slot_name: slot_name} do
      one = subscribe_as(conn, table, %{"sub" => "user-1"})
      delivered = fn -> streamed(conn, table, slot_name) |> Enum.concat() |> delivered() end

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'user-1')", [])
      assert delivered.() == [{1, one}]

      two = subscribe_as(conn, table, %{"sub" => "user-2"})
      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 'user-2')", [])
      assert delivered.() == [{2, two}]

      Subscriptions.delete_in_memory(table, [one])
      Postgrex.query!(conn, "insert into public.test (id, details) values (3, 'user-1')", [])
      assert delivered.() == []

      Postgrex.query!(conn, "alter table public.test disable row level security", [])
      three = subscribe_as(conn, table, %{"sub" => "user-3"})
      Postgrex.query!(conn, "insert into public.test (id, details) values (4, 'someone else')", [])
      assert delivered.() == Enum.sort([{4, two}, {4, three}])

      Postgrex.query!(conn, "alter table public.test enable row level security", [])
      Postgrex.query!(conn, "insert into public.test (id, details) values (5, 'user-2')", [])
      assert delivered.() == [{5, two}]
    end

    test "checks that return together go out in one emission", %{conn: conn, table: table, slot_name: slot_name} do
      users = for n <- 1..30, do: {"user-#{n}", subscribe_as(conn, table, %{"sub" => "user-#{n}"})}

      Postgrex.query!(
        conn,
        "insert into public.test (id, details) select n, 'user-' || n from generate_series(1, 30) n",
        []
      )

      assert [rows] = streamed(conn, table, slot_name)

      delivered = for [_, _, _, _, record, _, _, [id], []] <- rows, do: {Jason.decode!(record)["details"], id}
      assert Enum.sort(delivered) == Enum.sort(users)
      assert {:ok, %Postgrex.Result{rows: []}} = list(conn, table, slot_name)
    end

    test "a role that can't read the primary key gets error 401 for inserts, and deletes still go out",
         %{conn: conn, table: table, slot_name: slot_name} do
      id = subscribe_as(conn, table, %{"role" => "anon"})
      Postgrex.query!(conn, "revoke select on public.test from anon", [])
      Postgrex.query!(conn, "grant select (details) on public.test to anon", [])

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'a')", [])
      Postgrex.query!(conn, "delete from public.test where id = 1", [])

      assert [
               [
                 ["INSERT", _, _, _, "{}", "{}", nil, [^id], ["Error 401: Unauthorized"]],
                 ["DELETE", _, _, _, "{}", "{}", _, [^id], []]
               ]
             ] = streamed(conn, table, slot_name)

      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 'b')", [])

      assert [[["INSERT", _, _, _, "{}", "{}", nil, [^id], ["Error 401: Unauthorized"]]]] =
               streamed(conn, table, slot_name)
    end

    test "a user's subscriptions sharing a check each get only their own changes",
         %{conn: conn, table: table, slot_name: slot_name} do
      first = subscribe_as(conn, table, %{"sub" => "alice"}, %{"filter" => "id=eq.1"})
      second = subscribe_as(conn, table, %{"sub" => "alice"}, %{"filter" => "id=eq.2"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'alice'), (2, 'alice')", [])

      assert delivered(conn, table, slot_name) == [{1, first}, {2, second}]
    end

    test "a subscriber's delete waits for its other changes' checks, so they stay in slot order, without the insert of the deleted row",
         %{conn: conn, table: table, slot_name: slot_name} do
      for n <- 1..10, do: subscribe_as(conn, table, %{"sub" => "user-#{n}"})
      me = subscribe_as(conn, table, %{"sub" => "me"})

      Postgrex.query!(conn, "insert into public.test (id, details) values (2, 'me')", [])
      Postgrex.query!(conn, "insert into public.test (id, details) values (1, 'me')", [])
      Postgrex.query!(conn, "delete from public.test where id = 2", [])

      mine =
        for rows <- streamed(conn, table, slot_name),
            Enum.any?(rows, &(me in Enum.at(&1, 7))),
            do: for([type, _, _, _, _, _, _, ids, _] <- rows, me in ids, do: type)

      assert mine == [["INSERT", "DELETE"]]
    end
  end
end
