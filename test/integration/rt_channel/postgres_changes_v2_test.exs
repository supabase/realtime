defmodule Realtime.Integration.RtChannel.PostgresChangesV2Test do
  use RealtimeWeb.ConnCase,
    async: true,
    parameterize: [
      %{serializer: Phoenix.Socket.V1.JSONSerializer},
      %{serializer: RealtimeWeb.Socket.V2Serializer}
    ]

  import ExUnit.CaptureLog
  import Generators

  alias Phoenix.Socket.Message
  alias Realtime.Integration.WebsocketClient
  alias Realtime.PostgresChanges

  import PostgresChangesHelpers,
    only: [set_flag: 3, policy: 1, policy: 2, wait_for_poller: 1, wait_for_poller: 2, attach_undelivered: 1]

  @moduletag :capture_log

  @pgoutput_flag "postgres_changes_pgoutput"

  @columns [
    %{"name" => "id", "type" => "int4"},
    %{"name" => "details", "type" => "text"},
    %{"name" => "binary_data", "type" => "bytea"}
  ]

  setup [:checkout_tenant_connect_and_setup_postgres_changes, :enable_pgoutput]

  defp enable_pgoutput(%{tenant: tenant}), do: %{tenant: set_flag(@pgoutput_flag, tenant.external_id, true)}

  describe "insert, update and delete" do
    test "each event's subscription gets only the changes of that event", %{tenant: tenant, serializer: serializer} do
      [insert, update, delete] =
        subscribe(tenant, serializer, for(event <- ~w(INSERT UPDATE DELETE), do: %{event: event, schema: "public"}))

      assert [{_poller_pid, nil}] = Registry.lookup(PostgresChanges.BatchWorker.Registry, tenant.external_id)
      id = insert!(tenant, "test")
      query!(tenant, "update test set details = 'updated' where id = $1", [id])
      query!(tenant, "delete from test where id = $1", [id])

      assert changes("realtime:any", insert, 1) == [
               {"INSERT", %{"id" => id, "details" => "test", "binary_data" => nil}, nil}
             ]

      assert changes("realtime:any", update, 1) == [
               {"UPDATE", %{"id" => id, "details" => "updated", "binary_data" => nil}, %{"id" => id}}
             ]

      assert changes("realtime:any", delete, 1) == [{"DELETE", nil, %{"id" => id}}]
      refute_receive %Message{event: "postgres_changes"}, 300
    end

    test "handle insert with bytea data without double-encoding", %{tenant: tenant, serializer: serializer} do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public"}])
      query!(tenant, "insert into test (details, binary_data) values ('test', $1)", [<<1, 2, 3, 4, 5>>])

      # bytea arrives as hex without the \x prefix, the format clients already rely on
      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{"record" => %{"binary_data" => "0102030405"}, "type" => "INSERT"},
                         "ids" => [^sub_id]
                       }
                     },
                     2000
    end

    test "handle wildcard", %{tenant: tenant, serializer: serializer} do
      [sub_id] = subscribe(tenant, serializer, [%{event: "*", schema: "public"}])
      id = insert!(tenant, "test")
      query!(tenant, "update test set details = 'test' where id = $1", [id])
      query!(tenant, "delete from test where id = $1", [id])

      row = %{"id" => id, "details" => "test", "binary_data" => nil}

      for {type, record, old_record} <- [
            {"INSERT", row, nil},
            {"UPDATE", row, %{"id" => id}},
            {"DELETE", nil, %{"id" => id}}
          ] do
        assert_receive %Message{
                         event: "postgres_changes",
                         payload: %{
                           "data" =>
                             %{
                               "columns" => @columns,
                               "commit_timestamp" => _ts,
                               "errors" => nil,
                               "schema" => "public",
                               "table" => "test",
                               "type" => ^type
                             } = data,
                           "ids" => [^sub_id]
                         },
                         ref: nil,
                         topic: "realtime:any"
                       },
                       2000

        assert {data["record"], data["old_record"]} == {record, old_record}
      end
    end
  end

  describe "wait for subscription" do
    test "a write straight after the join reply is not missed", %{tenant: tenant, serializer: serializer} do
      assert_cdc_stopped(tenant)

      {socket, _} = get_connection(tenant, serializer)
      topic = "realtime:any"

      config = %{
        postgres_changes: [%{event: "INSERT", schema: "public"}],
        postgres_changes_options: %{wait: true, timeout: 15_000}
      }

      WebsocketClient.join(socket, topic, %{config: config})
      sub_id = :erlang.phash2(%{"event" => "INSERT", "schema" => "public"})

      assert_receive %Message{
                       event: "phx_reply",
                       payload: %{
                         "response" => %{
                           "postgres_changes" => [%{"event" => "INSERT", "id" => ^sub_id, "schema" => "public"}]
                         },
                         "status" => "ok"
                       },
                       topic: ^topic
                     },
                     20_000

      assert_receive %Message{
                       event: "system",
                       payload: %{
                         "channel" => "any",
                         "extension" => "postgres_changes",
                         "message" => "Subscribed to PostgreSQL",
                         "status" => "ok"
                       },
                       ref: nil,
                       topic: ^topic
                     },
                     500

      wait_for_poller(tenant.external_id)
      id = insert!(tenant, "test")

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{"record" => %{"details" => "test", "id" => ^id}, "type" => "INSERT"},
                         "ids" => [^sub_id]
                       },
                       topic: ^topic
                     },
                     2000
    end

    @tag :client_contract
    test "join is rejected when the subscription params are malformed", %{tenant: tenant, serializer: serializer} do
      {socket, _} = get_connection(tenant, serializer)
      topic = "realtime:any"

      config = %{
        postgres_changes: [%{event: "INSERT", schema: "public", table: "test", filter: "wrong"}],
        postgres_changes_options: %{wait: true, timeout: 15_000}
      }

      WebsocketClient.join(socket, topic, %{config: config})

      assert_receive %Message{
                       event: "phx_reply",
                       payload: %{"status" => "error", "response" => %{"reason" => reason}},
                       topic: ^topic
                     },
                     20_000

      assert reason =~ "RealtimeDisabledForConfiguration"
      assert reason =~ "Error parsing `filter` params"
    end
  end

  describe "driver" do
    test "a channel keeps the driver it joined with after the flag is turned off", %{
      tenant: tenant,
      serializer: serializer
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public"}])

      set_flag(@pgoutput_flag, tenant.external_id, false)

      # Subscribing again, as a channel does when the tenant's CDC tree goes away
      RealtimeWeb.Endpoint.broadcast(
        Realtime.Syn.PostgresCdc.down_topic(tenant.external_id),
        Realtime.Syn.PostgresCdc.down_event(),
        %{}
      )

      assert_receive %Message{event: "system", payload: %{"message" => "Subscribed to PostgreSQL"}}, 8000
      assert :undefined == :syn.lookup(Realtime.Syn.PostgresCdc.scope(tenant.external_id), tenant.external_id)

      wait_for_poller(tenant.external_id)
      id = insert!(tenant, "x")

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{"data" => %{"record" => %{"id" => ^id}}, "ids" => [^sub_id]},
                       topic: "realtime:any"
                     },
                     2000
    end
  end

  describe "select column filtering" do
    test "subscribe with select filters payload columns — INSERT", %{tenant: tenant, serializer: serializer} do
      [sub_id] =
        subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test", select: ["details"]}])

      id = insert!(tenant, "hello")

      # The primary key is always included, even when it is not selected
      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{
                           "columns" => [%{"name" => "id"}, %{"name" => "details"}],
                           "record" => record,
                           "type" => "INSERT"
                         },
                         "ids" => [^sub_id]
                       }
                     },
                     2000

      assert record == %{"id" => id, "details" => "hello"}
    end

    test "subscribe with an empty select delivers primary keys only — INSERT", %{
      tenant: tenant,
      serializer: serializer
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test", select: []}])
      id = insert!(tenant, "hello")

      # An empty select means primary keys only, distinct from omitting select, which delivers
      # all columns.
      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{"columns" => [%{"name" => "id"}], "record" => record, "type" => "INSERT"},
                         "ids" => [^sub_id]
                       }
                     },
                     2000

      assert record == %{"id" => id}
    end

    test "subscribe with select filters payload columns — UPDATE and DELETE", %{tenant: tenant, serializer: serializer} do
      changes =
        for event <- ~w(UPDATE DELETE), do: %{event: event, schema: "public", table: "test", select: ["details"]}

      [update, delete] = subscribe(tenant, serializer, changes)
      id = insert!(tenant, "before")
      query!(tenant, "update test set details = 'after' where id = $1", [id])
      query!(tenant, "delete from test where id = $1", [id])

      assert changes("realtime:any", update, 1) == [{"UPDATE", %{"id" => id, "details" => "after"}, %{"id" => id}}]
      assert changes("realtime:any", delete, 1) == [{"DELETE", nil, %{"id" => id}}]
    end

    test "select with filter only delivers matching rows with filtered columns", %{
      tenant: tenant,
      serializer: serializer
    } do
      change = %{event: "INSERT", schema: "public", table: "test", filter: "details=eq.match", select: ["details"]}
      subscribe(tenant, serializer, [change])

      insert!(tenant, "no-match")
      refute_receive %Message{event: "postgres_changes"}, 300

      id = insert!(tenant, "match")

      assert_receive %Message{event: "postgres_changes", payload: %{"data" => %{"record" => record}}}, 2000
      assert record == %{"id" => id, "details" => "match"}
    end

    test "payload size is reduced when using select — performance proxy", %{tenant: tenant, serializer: serializer} do
      # The subscriber with select joins first, to start the tenant's tree before the column is added
      subscribe(
        tenant,
        serializer,
        [%{event: "INSERT", schema: "public", table: "test", select: ["id"]}],
        "realtime:select"
      )

      query!(tenant, "alter table test add column if not exists large_text text")
      subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test"}], "realtime:full")

      query!(tenant, "insert into test (details, large_text) values ('hi', $1)", [String.duplicate("x", 2048)])

      assert_receive %Message{event: "postgres_changes", payload: %{"data" => full_data}, topic: "realtime:full"} =
                       full_msg,
                     2000

      assert_receive %Message{event: "postgres_changes", payload: %{"data" => select_data}, topic: "realtime:select"} =
                       select_msg,
                     2000

      assert byte_size(:erlang.term_to_binary(select_msg)) < byte_size(:erlang.term_to_binary(full_msg))
      assert Map.has_key?(full_data["record"], "large_text")
      refute Map.has_key?(select_data["record"], "large_text")
    end
  end

  describe "error handling" do
    test "error subscribing", %{tenant: tenant, serializer: serializer, db_conn: db_conn} do
      Postgrex.query!(db_conn, "drop publication if exists #{Integrations.publication()}", [])

      {socket, _} = get_connection(tenant, serializer)
      topic = "realtime:any"
      config = %{postgres_changes: [%{event: "INSERT", schema: "public"}]}

      log =
        capture_log(fn ->
          WebsocketClient.join(socket, topic, %{config: config})

          assert_receive %Message{
                           event: "system",
                           payload: %{
                             "channel" => "any",
                             "extension" => "postgres_changes",
                             "message" =>
                               "Unable to subscribe to changes with given parameters. Please check Realtime is enabled for the given connect parameters: [event: INSERT, schema: public, table: *, filters: [], select: nil]",
                             "status" => "error"
                           },
                           ref: nil,
                           topic: ^topic
                         },
                         8000
        end)

      assert log =~ "RealtimeDisabledForConfiguration"
      assert log =~ "Unable to subscribe to changes with given parameters"
    end

    test "a joined channel re-subscribes after the cdc tree goes down", %{tenant: tenant, serializer: serializer} do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public"}])
      assert_cdc_stopped(tenant)

      assert_receive %Message{
                       event: "system",
                       payload: %{"extension" => "postgres_changes", "status" => "ok"},
                       topic: "realtime:any"
                     },
                     20_000

      wait_for_poller(tenant.external_id)
      id = insert!(tenant, "after down")

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{"record" => %{"details" => "after down", "id" => ^id}, "type" => "INSERT"},
                         "ids" => [^sub_id]
                       },
                       ref: nil,
                       topic: "realtime:any"
                     },
                     2000
    end

    test "handle nil postgres changes params as empty param changes", %{tenant: tenant, serializer: serializer} do
      {socket, _} = get_connection(tenant, serializer)
      topic = "realtime:any"
      WebsocketClient.join(socket, topic, %{config: %{postgres_changes: [nil]}})

      assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^topic}, 200
      refute_receive %Message{event: "system", payload: %{"message" => "Subscribed to PostgreSQL"}}, 1000
    end
  end

  describe "row level security" do
    test "each user gets only the rows their policy lets them see, and every delete with only its key",
         %{tenant: tenant, serializer: serializer, db_conn: db_conn} do
      Postgrex.query!(db_conn, "alter table public.test replica identity full", [])
      policy(db_conn)
      [alice, bob] = subscribe_users(tenant, serializer, ["alice", "bob"])

      alice_row = insert!(tenant, "alice")
      bob_row = insert!(tenant, "bob")
      assert [{"INSERT", %{"id" => ^alice_row}, nil}] = changes("realtime:alice", alice, 1)
      assert [{"INSERT", %{"id" => ^bob_row}, nil}] = changes("realtime:bob", bob, 1)

      query!(tenant, "delete from test where id = $1", [alice_row])

      for {topic, sub_id} <- [{"realtime:alice", alice}, {"realtime:bob", bob}] do
        assert changes(topic, sub_id, 1) == [{"DELETE", nil, %{"id" => alice_row}}]
      end

      refute_receive %Message{event: "postgres_changes"}, 300
    end

    test "under replica identity full, an update's old_record carries the primary key and the selected columns, and a delete's only the key",
         %{tenant: tenant, serializer: serializer, db_conn: db_conn} do
      Postgrex.query!(db_conn, "alter table public.test replica identity full", [])
      policy(db_conn)
      selected = %{event: "*", schema: "public", table: "test", select: ["binary_data"]}

      [projected] =
        subscribe(tenant, serializer, [selected], "realtime:projected", role: "authenticated", claims: %{sub: "alice"})

      [full] = subscribe_users(tenant, serializer, ["alice"])
      [bob] = subscribe(tenant, serializer, [selected], "realtime:bob", role: "authenticated", claims: %{sub: "bob"})
      row = insert!(tenant, "alice")
      assert [{"INSERT", _, nil}] = changes("realtime:projected", projected, 1)
      assert [{"INSERT", _, nil}] = changes("realtime:alice", full, 1)

      query!(tenant, "update test set binary_data = '\\x01' where id = $1", [row])

      assert [{"UPDATE", _, projected_old}] = changes("realtime:projected", projected, 1)
      assert [{"UPDATE", _, full_old}] = changes("realtime:alice", full, 1)

      assert {projected_old, full_old} ==
               {%{"id" => row, "binary_data" => nil}, %{"id" => row, "details" => "alice", "binary_data" => nil}}

      query!(tenant, "delete from test where id = $1", [row])

      for {topic, sub_id} <- [{"realtime:projected", projected}, {"realtime:alice", full}, {"realtime:bob", bob}] do
        assert changes(topic, sub_id, 1) == [{"DELETE", nil, %{"id" => row}}]
      end

      refute_receive %Message{event: "postgres_changes"}, 300
    end

    test "a row inserted, updated and deleted in one transaction reaches its subscribers as the delete alone",
         %{tenant: tenant, serializer: serializer, db_conn: db_conn} do
      policy(db_conn)
      [alice, bob] = subscribe_users(tenant, serializer, ["alice", "bob"])

      {:ok, id} =
        Postgrex.transaction(subs_pool(tenant), fn conn ->
          %{rows: [[id]]} = Postgrex.query!(conn, "insert into test (details) values ('alice') returning id", [])
          Postgrex.query!(conn, "update test set binary_data = '\\x01' where id = $1", [id])
          Postgrex.query!(conn, "delete from test where id = $1", [id])
          id
        end)

      for {topic, sub_id} <- [{"realtime:alice", alice}, {"realtime:bob", bob}] do
        assert changes(topic, sub_id, 1) == [{"DELETE", nil, %{"id" => id}}]
      end

      refute_receive %Message{event: "postgres_changes"}, 300
    end
  end

  describe "filters on other column types" do
    test "an is.null filter on a json column delivers only the rows where it is null", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      Postgrex.query!(db_conn, "alter table public.test add column payload json", [])

      record =
        only_insert(tenant, serializer, "payload=is.null", fn ->
          query!(tenant, ~s|insert into test (details, payload) values ('set', '{"a":1}')|)
          insert!(tenant, "unset")
        end)

      assert %{"details" => "unset", "payload" => nil} = record
    end

    test "a filter whose operator the column type doesn't have fails the subscription with a system message", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      Postgrex.query!(db_conn, "alter table public.test add column payload json", [])
      {socket, _} = get_connection(tenant, serializer)
      topic = "realtime:any"
      config = %{postgres_changes: [%{event: "INSERT", schema: "public", table: "test", filter: "payload=eq.{}"}]}

      log =
        capture_log(fn ->
          WebsocketClient.join(socket, topic, %{config: config})

          assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^topic}, 500

          assert_receive %Message{
                           event: "system",
                           payload: %{"extension" => "postgres_changes", "status" => "error", "message" => message},
                           topic: ^topic
                         },
                         8000

          assert message =~ "is not supported for column type"
        end)

      assert log =~ "is not supported for column type"
    end
  end

  describe "privileges" do
    test "a role that can't read the primary key gets the change with error 401 and no record", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test"}])
      Postgrex.query!(db_conn, "revoke select on public.test from anon", [])
      Postgrex.query!(db_conn, "grant select (details) on public.test to anon", [])

      insert!(tenant, "hidden")

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{
                         "data" => %{"type" => "INSERT", "record" => record, "errors" => ["Error 401: Unauthorized"]},
                         "ids" => [^sub_id]
                       }
                     },
                     2000

      assert record == %{}
    end
  end

  describe "streaming" do
    test "a change arrives as its commit is streamed, well under the old polling interval", %{
      tenant: tenant,
      serializer: serializer
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test"}])
      started = System.monotonic_time(:millisecond)
      id = insert!(tenant, "streamed")

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{"data" => %{"record" => %{"id" => ^id, "details" => "streamed"}}, "ids" => [^sub_id]}
                     },
                     2000

      # Postgres Changes v1 polls every 100ms by default.
      assert System.monotonic_time(:millisecond) - started < 100
    end

    test "a backlog larger than the stream's buffer arrives whole and in order", %{
      tenant: tenant,
      serializer: serializer
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test"}])

      ids =
        while_poller_held(tenant, fn ->
          # 120 rows of 20kB: more than the 2MiB a stream holds by default.
          for i <- 1..120 do
            %{rows: [[id]]} =
              query!(tenant, "insert into test (details) values (repeat($1, 20000)) returning id", [
                to_string(rem(i, 10))
              ])

            id
          end
        end)

      assert for({"INSERT", %{"id" => id}, nil} <- changes("realtime:any", sub_id, 120), do: id) == ids
    end
  end

  describe "filters" do
    test "an eq filter on an int column matches a value written with a leading zero", %{
      tenant: tenant,
      serializer: serializer
    } do
      insert = fn -> query!(tenant, "insert into test (id, details) values (10, 'ten'), (1, 'one')") end

      assert only_insert(tenant, serializer, "id=eq.01", insert) == %{
               "id" => 1,
               "details" => "one",
               "binary_data" => nil
             }
    end

    test "an eq filter on a uuid column matches a value written in another case", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      Postgrex.query!(db_conn, "alter table public.test add column ref uuid", [])
      ref = "6f1c2c0e-8b1a-4f5e-9a3b-0c2d4e6f8a1b"
      sql = "insert into test (details, ref) values ('other', gen_random_uuid()), ('match', $1::text::uuid)"

      assert %{"details" => "match", "ref" => ^ref} =
               only_insert(tenant, serializer, "ref=eq.#{String.upcase(ref)}", fn -> query!(tenant, sql, [ref]) end)
    end

    test "eq and gt filters on one subscription deliver only the rows that match both", %{
      tenant: tenant,
      serializer: serializer
    } do
      insert = fn -> query!(tenant, "insert into test (id, details) values (1, 'a'), (6, 'b'), (7, 'a')") end
      assert %{"id" => 7, "details" => "a"} = only_insert(tenant, serializer, "details=eq.a,id=gt.5", insert)
    end

    test "a neq filter delivers every row but the ones with that value", %{tenant: tenant, serializer: serializer} do
      insert = fn -> insert!(tenant, "skip") && insert!(tenant, "keep") end
      assert %{"details" => "keep"} = only_insert(tenant, serializer, "details=neq.skip", insert)
    end
  end

  describe "undelivered changes" do
    test "a change whose RLS check fails reaches no one and counts as undelivered for the tenant", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      policy(db_conn, "details::int > 0")

      tenant_id = tenant.external_id
      handler = attach_undelivered(tenant_id)
      change = %{event: "INSERT", schema: "public", table: "test"}
      subscribe(tenant, serializer, [change], "realtime:any", role: "authenticated", claims: %{sub: "alice"})

      log =
        capture_log(fn ->
          insert!(tenant, "not a number")

          assert_receive {^handler, %{count: 1}, %{tenant: ^tenant_id, reason: :rls_check_failed}}, 5_000
        end)

      assert log =~ "[error] RlsCheckFailed"
      assert log =~ "invalid input syntax for type integer"
      refute_receive %Message{event: "postgres_changes"}, 300
    end
  end

  describe "flag turned off" do
    test "the tenant's tree stops on its next check and the channel subscribes again on Postgres Changes v1", %{
      tenant: tenant,
      serializer: serializer,
      db_conn: db_conn
    } do
      [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public"}])
      tenant_id = tenant.external_id
      {sup, %{manager: manager}} = :syn.lookup(PostgresChanges.scope(tenant_id), tenant_id)
      ref = Process.monitor(sup)

      set_flag(@pgoutput_flag, tenant_id, false)

      log =
        capture_log(fn ->
          # Every @check_no_users_interval (60s)
          send(manager, :check_no_users)
          assert_receive {:DOWN, ^ref, :process, ^sup, {:shutdown, :driver_changed}}, 5_000

          assert_receive %Message{
                           event: "system",
                           payload: %{"message" => "Subscribed to PostgreSQL", "status" => "ok"},
                           topic: "realtime:any"
                         },
                         10_000
        end)

      assert log =~ "[info] Stopping Postgres Changes v2 for tenant: the tenant no longer uses it"
      assert :syn.lookup(PostgresChanges.scope(tenant_id), tenant_id) == :undefined
      assert [] = Registry.lookup(PostgresChanges.BatchWorker.Registry, tenant_id)
      wait_for_poller(tenant.external_id, Extensions.PostgresCdcRls.ReplicationPoller)

      %{rows: [[id]]} = Postgrex.query!(db_conn, "insert into test (details) values ('on v1') returning id", [])

      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{"data" => %{"record" => %{"id" => ^id, "details" => "on v1"}}, "ids" => [^sub_id]},
                       topic: "realtime:any"
                     },
                     5_000

      refute_receive %Message{event: "postgres_changes"}, 300
      assert :syn.lookup(PostgresChanges.scope(tenant_id), tenant_id) == :undefined
    end
  end

  # Joins `topic` with `changes` and waits until it is subscribed and the tenant's poller reads its
  # slot. Returns the id the reply gives each change. `connection` goes to `get_connection/3`.
  defp subscribe(tenant, serializer, changes, topic \\ "realtime:any", connection \\ []) do
    {socket, _} = get_connection(tenant, serializer, connection)
    WebsocketClient.join(socket, topic, %{config: %{postgres_changes: changes}})
    "realtime:" <> channel = topic
    params = Enum.map(changes, &Map.new(&1, fn {key, value} -> {Atom.to_string(key), value} end))
    ids = Enum.map(params, &:erlang.phash2/1)
    replied = Enum.zip_with(params, ids, &Map.put(&1, "id", &2))

    assert_receive %Message{
                     event: "phx_reply",
                     payload: %{"response" => %{"postgres_changes" => ^replied}, "status" => "ok"},
                     ref: "1",
                     topic: ^topic
                   },
                   200

    assert_receive %Message{
                     event: "system",
                     payload: %{
                       "channel" => ^channel,
                       "extension" => "postgres_changes",
                       "message" => "Subscribed to PostgreSQL",
                       "status" => "ok"
                     },
                     ref: nil,
                     topic: ^topic
                   },
                   8000

    wait_for_poller(tenant.external_id)
    ids
  end

  # Subscribes to inserts on public.test that pass `filter`, runs `insert` and returns the record of
  # the one insert that arrives.
  defp only_insert(tenant, serializer, filter, insert) do
    [sub_id] = subscribe(tenant, serializer, [%{event: "INSERT", schema: "public", table: "test", filter: filter}])
    insert.()
    assert [{"INSERT", record, nil}] = changes("realtime:any", sub_id, 1)
    refute_receive %Message{event: "postgres_changes"}, 300
    record
  end

  # Each user joins "realtime:<user>" for every change of public.test as authenticated.
  defp subscribe_users(tenant, serializer, users) do
    change = %{event: "*", schema: "public", table: "test"}

    for user <- users do
      [id] = subscribe(tenant, serializer, [change], "realtime:#{user}", role: "authenticated", claims: %{sub: user})
      id
    end
  end

  # The next `n` changes on `topic`, each for `sub_id` alone, as {type, record, old_record} in the
  # order they arrived.
  defp changes(topic, sub_id, n) do
    for _ <- 1..n do
      assert_receive %Message{
                       event: "postgres_changes",
                       payload: %{"data" => %{"type" => type} = data, "ids" => [^sub_id]},
                       topic: ^topic
                     },
                     2000

      {type, data["record"], data["old_record"]}
    end
  end

  # Runs `fun` while the tenant's stream doesn't read its slot, so what it writes is streamed at
  # once, in one batch if it fits the stream's buffer.
  defp while_poller_held(tenant, fun) do
    [{poller, _}] = Registry.lookup(PostgresChanges.BatchWorker.Registry, tenant.external_id)
    %{stream: stream} = :sys.get_state(poller)
    :ok = :sys.suspend(stream)

    try do
      fun.()
    after
      :sys.resume(stream)
    end
  end

  defp insert!(tenant, details) do
    %{rows: [[id]]} = query!(tenant, "insert into test (details) values ($1) returning id", [details])
    id
  end

  defp query!(tenant, sql, params \\ []), do: Postgrex.query!(subs_pool(tenant), sql, params)

  defp assert_cdc_stopped(tenant) do
    PostgresChanges.handle_stop(tenant.external_id, 5000)
    assert_eventually :syn.lookup(PostgresChanges.scope(tenant.external_id), tenant.external_id) == :undefined
  end

  # The pool the tenant's PostgresChanges.SubscriptionManager validates subscriptions on.
  defp subs_pool(tenant) do
    args = %{"id" => tenant.external_id, "region" => "us-east-1"}
    {:ok, {_manager, conn, _subscriptions_table}} = PostgresChanges.handle_connect(args)
    conn
  end
end
