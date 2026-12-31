defmodule Realtime.MessagesTest do
  # usage of Clustered
  use Realtime.DataCase, async: false

  alias Realtime.Api.Message
  alias Realtime.Database
  alias Realtime.Messages
  alias Realtime.Tenants.Repo

  setup do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, conn} = Database.connect(tenant, "realtime_test", :stop)

    date_start = Date.utc_today() |> Date.add(-10)
    date_end = Date.utc_today()
    create_messages_partitions(conn, date_start, date_end)

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    :telemetry.attach(
      __MODULE__,
      [:realtime, :broadcast, :replay],
      &__MODULE__.handle_telemetry/4,
      pid: self()
    )

    %{conn: conn, tenant: tenant, date_start: date_start, date_end: date_end}
  end

  describe "persist/6" do
    test "inserts a message marked as already broadcast", %{conn: conn, tenant: tenant} do
      topic = random_string()

      assert {:ok, id} = persist_and_wait(conn, tenant.id, topic, "test", {:json, %{"a" => "b"}})

      assert {:ok,
              [
                %Message{
                  id: ^id,
                  topic: ^topic,
                  extension: :broadcast,
                  private: true,
                  skip_broadcast: true
                }
              ]} = Repo.all(conn, Message, Message)
    end

    test "binary is stored as binary even when it is valid JSON", %{conn: conn, tenant: tenant} do
      topic = random_string()
      binary = ~s({"a":"b"})

      assert {:ok, id} = persist_and_wait(conn, tenant.id, topic, "test", {:binary, binary})

      assert {:ok, [%Message{id: ^id, payload: nil, binary_payload: ^binary}]} = Repo.all(conn, Message, Message)
    end

    test "distributed store", %{conn: conn, tenant: tenant} do
      topic = random_string()

      {:ok, node} = Clustered.start()

      # Call remote node passing the database connection that is local to this node
      ref = make_ref()
      args = [conn, tenant.id, topic, "test", {:json, %{"a" => "b"}}, [reply_to: {self(), ref}]]
      assert :ok = :erpc.call(node, Messages, :persist, args)
      assert_receive {^ref, {:ok, id}}, 5_000

      assert {:ok, [%Message{id: ^id, topic: ^topic}]} = Repo.all(conn, Message, Message)
    end

    test "distributed store without reply_to", %{conn: conn, tenant: tenant} do
      topic = random_string()

      {:ok, node} = Clustered.start()

      args = [conn, tenant.id, topic, "test", {:json, %{"a" => "b"}}, []]
      assert :ok = :erpc.call(node, Messages, :persist, args)

      assert_eventually {:ok, [%Message{topic: ^topic}]} = Repo.all(conn, Message, Message)
    end

    test "distributed store fails when the node of the database connection is not connected", %{tenant: tenant} do
      {:ok, peer, _node} = Clustered.start_disconnected()
      conn = :peer.call(peer, :erlang, :self, [])
      ref = make_ref()

      assert :ok = Messages.persist(conn, tenant.id, "t", "test", {:json, %{}}, reply_to: {self(), ref})
      assert_receive {^ref, {:error, :persistence_unavailable}}
      assert Messages.persist(conn, tenant.id, "t", "test", {:json, %{}}) == {:error, :persistence_unavailable}
    end
  end

  defp tenant_metadata(tenant), do: Realtime.Telemetry.tenant_metadata(tenant)

  describe "replay/5" do
    test "invalid replay params", %{tenant: tenant} do
      assert Messages.replay(self(), tenant_metadata(tenant), "a topic", "not a number", 123) ==
               {:error, :invalid_replay_params}

      assert Messages.replay(self(), tenant_metadata(tenant), "a topic", 123, "not a number") ==
               {:error, :invalid_replay_params}

      assert Messages.replay(self(), tenant_metadata(tenant), "a topic", 253_402_300_800_000, 10) ==
               {:error, :invalid_replay_params}
    end

    test "empty replay", %{conn: conn} do
      assert Messages.replay(conn, Realtime.Telemetry.tenant_metadata("tenant_id", "us-east-1"), "test", 0, 10) ==
               {:ok, [], MapSet.new()}
    end

    test "an expired message is not replayed", %{conn: conn, tenant: tenant} do
      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
        "expires_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
        "event" => "gone",
        "extension" => "broadcast",
        "topic" => "ttl",
        "private" => true,
        "payload" => %{"value" => "gone"}
      })

      kept =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
          "expires_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(1, :hour),
          "event" => "kept",
          "extension" => "broadcast",
          "topic" => "ttl",
          "private" => true,
          "payload" => %{"value" => "kept"}
        })

      assert {:ok, [replayed], ids} = Messages.replay(conn, tenant_metadata(tenant), "ttl", 0, 10)
      assert replayed.id == kept.id
      assert ids == MapSet.new([kept.id])
    end

    test "a message with no expiry is replayed", %{conn: conn, tenant: tenant} do
      forever =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
          "event" => "forever",
          "extension" => "broadcast",
          "topic" => "no-ttl",
          "private" => true,
          "payload" => %{"value" => "forever"}
        })

      assert {:ok, [replayed], _ids} = Messages.replay(conn, tenant_metadata(tenant), "no-ttl", 0, 10)
      assert replayed.id == forever.id
    end

    test "a message with no expiry is not replayed once it is older than the maximum ttl", %{
      conn: conn,
      tenant: tenant
    } do
      max_hours = div(Messages.max_ttl_seconds(), 3600)
      too_old_at = NaiveDateTime.utc_now() |> NaiveDateTime.add(-(max_hours + 1), :hour)

      # The fixture only creates partitions from yesterday on. Create the older ones, like a
      # partition the janitor has not dropped yet, so only the replay bound can skip the row.
      create_messages_partitions(conn, NaiveDateTime.to_date(too_old_at), Date.utc_today())

      message_fixture(tenant, %{
        "inserted_at" => too_old_at,
        "event" => "too-old",
        "extension" => "broadcast",
        "topic" => "no-ttl-old",
        "private" => true,
        "payload" => %{"value" => "too-old"}
      })

      kept =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-(max_hours - 1), :hour),
          "event" => "kept",
          "extension" => "broadcast",
          "topic" => "no-ttl-old",
          "private" => true,
          "payload" => %{"value" => "kept"}
        })

      assert {:ok, [replayed], ids} = Messages.replay(conn, tenant_metadata(tenant), "no-ttl-old", 0, 10)
      assert replayed.id == kept.id
      assert ids == MapSet.new([kept.id])
    end

    test "a since later than the maximum ttl bound still applies", %{conn: conn, tenant: tenant} do
      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :hour),
        "event" => "before-since",
        "extension" => "broadcast",
        "topic" => "no-ttl-since",
        "private" => true,
        "payload" => %{"value" => "before-since"}
      })

      kept =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "after-since",
          "extension" => "broadcast",
          "topic" => "no-ttl-since",
          "private" => true,
          "payload" => %{"value" => "after-since"}
        })

      since = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.to_unix(:millisecond)

      assert {:ok, [replayed], _ids} = Messages.replay(conn, tenant_metadata(tenant), "no-ttl-since", since, 10)
      assert replayed.id == kept.id
    end

    test "replay respects limit", %{conn: conn, tenant: tenant} do
      external_id = tenant.external_id

      m1 =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "new",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "new"}
        })

      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
        "event" => "old",
        "extension" => "broadcast",
        "topic" => "test",
        "private" => true,
        "payload" => %{"value" => "old"}
      })

      assert Messages.replay(conn, tenant_metadata(tenant), "test", 0, 1) == {:ok, [m1], MapSet.new([m1.id])}

      assert_receive {
        :telemetry,
        [:realtime, :broadcast, :replay],
        %{latency: _, messages: 1},
        %{tenant: ^external_id, tenant_region: "us-east-1"}
      }
    end

    test "replay telemetry counts every replayed message", %{conn: conn, tenant: tenant} do
      external_id = tenant.external_id

      for i <- 1..3 do
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-i, :minute),
          "event" => "event_#{i}",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => i}
        })
      end

      assert {:ok, messages, _} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10)
      assert length(messages) == 3

      assert_receive {:telemetry, [:realtime, :broadcast, :replay], %{messages: 3}, %{tenant: ^external_id}}
    end

    test "replay private topic only", %{conn: conn, tenant: tenant} do
      privatem =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "new",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "new"}
        })

      message_fixture(tenant, %{
        "private" => false,
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
        "event" => "old",
        "extension" => "broadcast",
        "topic" => "test",
        "payload" => %{"value" => "old"}
      })

      assert Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10) ==
               {:ok, [privatem], MapSet.new([privatem.id])}
    end

    test "replay includes broadcasts already sent over WebSocket, excludes presence", %{conn: conn, tenant: tenant} do
      broadcastedm =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "new",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "new"},
          "skip_broadcast" => true
        })

      broadcastm =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
          "event" => "old",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "old"}
        })

      message_fixture(tenant, %{
        "private" => true,
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-3, :minute),
        "event" => "presence",
        "extension" => "presence",
        "topic" => "test",
        "payload" => %{"value" => "presence"}
      })

      assert Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10) ==
               {:ok, [broadcastm, broadcastedm], MapSet.new([broadcastedm.id, broadcastm.id])}
    end

    test "replay binary payloads", %{conn: conn, tenant: tenant} do
      message =
        message_fixture(tenant, %{
          "event" => "bin",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "binary_payload" => <<0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0xFF>>
        })

      assert Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10) == {:ok, [message], MapSet.new([message.id])}
    end

    test "replay binary and json payloads in insertion order", %{conn: conn, tenant: tenant} do
      binary_message =
        message_fixture(tenant, %{
          "event" => "bin",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "binary_payload" => <<1, 2, 3>>
        })

      json_message =
        message_fixture(tenant, %{
          "event" => "json",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "json"}
        })

      assert Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10) ==
               {:ok, [binary_message, json_message], MapSet.new([binary_message.id, json_message.id])}
    end

    test "replay messages sent in one transaction in the order they were sent", %{conn: conn, tenant: tenant} do
      {:ok, _} =
        Postgrex.transaction(conn, fn conn ->
          for value <- 1..5 do
            Postgrex.query!(
              conn,
              "SELECT realtime.send(jsonb_build_object('value', $1::int), 'event', 'test', TRUE::bool)",
              [value]
            )
          end
        end)

      assert {:ok, messages, _ids} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10)
      assert Enum.map(messages, & &1.payload["value"]) == [1, 2, 3, 4, 5]

      updated_at = Enum.map(messages, & &1.updated_at)
      assert updated_at == Enum.uniq(updated_at)
      assert updated_at == Enum.sort(updated_at, NaiveDateTime)
    end

    test "replay payloads that aren't objects in the order they were sent", %{conn: conn, tenant: tenant} do
      values = [[1, 2, 3], "hello", 42, true, false, 0, "", [], nil, 1.5]

      {:ok, _} =
        Postgrex.transaction(conn, fn conn ->
          for value <- values do
            Postgrex.query!(
              conn,
              "SELECT realtime.send($1::text::jsonb, 'event', 'test', TRUE::bool)",
              [Jason.encode!(value)]
            )
          end
        end)

      assert {:ok, messages, ids} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 25)
      assert Enum.map(messages, & &1.payload) == values
      assert MapSet.size(ids) == length(values)
    end

    test "replay messages sent from a session that is not in UTC", %{conn: conn, tenant: tenant} do
      {:ok, _} =
        Postgrex.transaction(conn, fn conn ->
          Postgrex.query!(conn, "SET LOCAL timezone TO 'Asia/Tokyo'", [])

          Postgrex.query!(
            conn,
            "SELECT realtime.send(jsonb_build_object('value', 1), 'event', 'test', TRUE::bool)",
            []
          )
        end)

      assert {:ok, [message], _ids} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 10)

      now = NaiveDateTime.utc_now()
      assert abs(NaiveDateTime.diff(message.inserted_at, now)) < 5
      assert abs(NaiveDateTime.diff(message.updated_at, now)) < 5
    end

    test "replay respects since", %{conn: conn, tenant: tenant} do
      m1 =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
          "event" => "first",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "first"}
        })

      m2 =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "second",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "second"}
        })

      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-10, :minute),
        "event" => "old",
        "extension" => "broadcast",
        "topic" => "test",
        "private" => true,
        "payload" => %{"value" => "old"}
      })

      since = DateTime.utc_now() |> DateTime.add(-3, :minute) |> DateTime.to_unix(:millisecond)

      assert Messages.replay(conn, tenant_metadata(tenant), "test", since, 10) ==
               {:ok, [m1, m2], MapSet.new([m1.id, m2.id])}
    end

    test "replay returns more than 25 messages with the default max of 100", %{conn: conn, tenant: tenant} do
      assert Application.get_env(:realtime, :broadcast_replay_max_messages) == 100

      for _i <- 1..30 do
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now(),
          "event" => "event",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "message"}
        })
      end

      assert {:ok, messages, set} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 30)
      assert length(messages) == 30
      assert MapSet.size(set) == 30
    end

    test "replay caps limit at broadcast_replay_max_messages", %{conn: conn, tenant: tenant} do
      previous = Application.get_env(:realtime, :broadcast_replay_max_messages)
      Application.put_env(:realtime, :broadcast_replay_max_messages, 5)
      on_exit(fn -> Application.put_env(:realtime, :broadcast_replay_max_messages, previous) end)

      for _i <- 1..8 do
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now(),
          "event" => "event",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "message"}
        })
      end

      assert {:ok, messages, set} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 30)
      assert length(messages) == 5
      assert MapSet.size(set) == 5
    end

    test "replay respects hard min limit of 1", %{conn: conn, tenant: tenant} do
      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now(),
        "event" => "event",
        "extension" => "broadcast",
        "topic" => "test",
        "private" => true,
        "payload" => %{"value" => "message"}
      })

      assert {:ok, messages, set} = Messages.replay(conn, tenant_metadata(tenant), "test", 0, 0)
      assert length(messages) == 1
      assert MapSet.size(set) == 1
    end

    test "distributed replay", %{conn: conn, tenant: tenant} do
      m =
        message_fixture(tenant, %{
          "inserted_at" => NaiveDateTime.utc_now(),
          "event" => "event",
          "extension" => "broadcast",
          "topic" => "test",
          "private" => true,
          "payload" => %{"value" => "message"}
        })

      {:ok, node} = Clustered.start()

      # Call remote node passing the database connection that is local to this node
      assert :erpc.call(node, Messages, :replay, [conn, tenant_metadata(tenant), "test", 0, 30]) ==
               {:ok, [m], MapSet.new([m.id])}
    end

    test "distributed replay error", %{tenant: tenant} do
      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now(),
        "event" => "event",
        "extension" => "broadcast",
        "topic" => "test",
        "private" => true,
        "payload" => %{"value" => "message"}
      })

      {:ok, node} = Clustered.start()

      # Call remote node passing the database connection that is local to this node
      pid = spawn(fn -> :ok end)

      assert :erpc.call(node, Messages, :replay, [pid, tenant_metadata(tenant), "test", 0, 30]) ==
               {:error, :failed_to_replay_messages}

      external_id = tenant.external_id
      assert_receive {:telemetry, [:realtime, :broadcast, :replay], %{messages: 0}, %{tenant: ^external_id}}
    end
  end

  describe "replay_query/4" do
    test "bounds since by the maximum ttl, so a message with no expiry stops replaying", %{
      conn: conn,
      tenant: tenant
    } do
      topic = random_string()

      message_fixture(tenant, %{
        "inserted_at" => NaiveDateTime.utc_now(),
        "event" => "no-ttl",
        "extension" => "broadcast",
        "topic" => topic,
        "private" => true,
        "payload" => %{"value" => "no-ttl"}
      })

      since = ~N[1970-01-01 00:00:00]
      just_inside = NaiveDateTime.add(NaiveDateTime.utc_now(), Messages.max_ttl_seconds() - 60, :second)
      just_past = NaiveDateTime.add(NaiveDateTime.utc_now(), Messages.max_ttl_seconds() + 60, :second)

      assert {:ok, [%Message{event: "no-ttl"}]} =
               Repo.all(conn, Messages.replay_query(topic, since, just_inside, 10), Message)

      assert {:ok, []} = Repo.all(conn, Messages.replay_query(topic, since, just_past, 10), Message)
    end

    test "use the replay index", %{tenant: tenant} do
      now = NaiveDateTime.utc_now()
      query = Messages.replay_query("topic", NaiveDateTime.add(now, -72, :hour), now, 25)
      {:ok, settings} = Database.from_tenant(tenant, "realtime_test", :stop)

      config = [
        hostname: settings.hostname,
        port: settings.port,
        database: settings.database,
        username: settings.username,
        password: settings.password,
        pool: DBConnection.ConnectionPool
      ]

      {:ok, {:ok, [%{"Plan" => plan}]}} =
        Realtime.Repo.with_dynamic_repo(config, fn _repo ->
          Realtime.Repo.transaction(fn ->
            Realtime.Repo.query!("SET LOCAL enable_seqscan = off")
            Realtime.Repo.query!("SET LOCAL enable_bitmapscan = off")
            Realtime.Repo.explain(:all, query, format: :map, wrap_in_transaction: false)
          end)
        end)

      scans = plan |> plan_nodes() |> Enum.filter(&(&1["Node Type"] =~ "Scan"))

      assert scans != []

      for scan <- scans do
        assert "Index Scan" in [scan["Node Type"], scan["Custom Scan Subtype"]]
        assert %{"Index Cond" => index_cond} = scan
        assert index_cond =~ "topic ="
        assert index_cond =~ "COALESCE(expires_at"
        refute Map.has_key?(scan, "Filter")
      end
    end
  end

  describe "delete_old_messages/1" do
    test "delete_old_messages/1 deletes messages older than 72 hours", %{
      conn: conn,
      tenant: tenant,
      date_start: date_start,
      date_end: date_end
    } do
      utc_now = NaiveDateTime.utc_now()
      limit = NaiveDateTime.add(utc_now, -72, :hour)

      messages =
        for date <- Date.range(date_start, date_end) do
          inserted_at = date |> NaiveDateTime.new!(Time.new!(0, 0, 0))
          message_fixture(tenant, %{inserted_at: inserted_at})
        end

      assert length(messages) == 11

      to_keep =
        Enum.reject(
          messages,
          &(NaiveDateTime.compare(NaiveDateTime.beginning_of_day(limit), &1.inserted_at) == :gt)
        )

      assert :ok = Messages.delete_old_messages(conn)
      {:ok, current} = Repo.all(conn, from(m in Message), Message)

      assert Enum.sort(current) == Enum.sort(to_keep)
    end
  end

  describe "parse_persist/1" do
    @max Messages.max_ttl_seconds()

    test "asking to save without a ttl leaves the ttl unset, so the retention applies" do
      assert {:ok, %{ttl: nil}} = Messages.parse_persist(true)
      assert {:ok, %{ttl: nil}} = Messages.parse_persist("true")
      assert {:ok, %{ttl: nil}} = Messages.parse_persist(%{})
      assert {:ok, %{ttl: nil}} = Messages.parse_persist(%{"ttl" => nil})
    end

    test "not asking to save means nil" do
      assert {:ok, nil} = Messages.parse_persist(nil)
      assert {:ok, nil} = Messages.parse_persist(false)
      assert {:ok, nil} = Messages.parse_persist("false")
    end

    test "a whole number of seconds is taken" do
      assert {:ok, %{ttl: 3600}} = Messages.parse_persist(%{"ttl" => 3600})
      assert {:ok, %{ttl: 1}} = Messages.parse_persist(%{"ttl" => 1})
    end

    test "the query string sends seconds as a string" do
      assert {:ok, %{ttl: 3600}} = Messages.parse_persist(%{"ttl" => "3600"})
      assert {:ok, %{ttl: @max}} = Messages.parse_persist(%{"ttl" => to_string(@max)})
    end

    test "the maximum is accepted and anything past it is not" do
      assert {:ok, %{ttl: @max}} = Messages.parse_persist(%{"ttl" => @max})
      assert {:error, :invalid_ttl} = Messages.parse_persist(%{"ttl" => @max + 1})
      assert {:error, :invalid_ttl} = Messages.parse_persist(%{"ttl" => to_string(@max + 1)})
    end

    test "zero, negative, and anything that is not a whole number of seconds are refused" do
      for bad <- [0, -1, "0", "-1", "1h", "3600s", "", 3.5, :not_a_number, []] do
        assert {:error, :invalid_ttl} = Messages.parse_persist(%{"ttl" => bad}),
               "expected ttl #{inspect(bad)} to be refused"
      end
    end

    test "a persist value that is neither a flag nor a map is refused" do
      for bad <- [1, "yes", :persist, []] do
        assert {:error, :invalid_ttl} = Messages.parse_persist(bad), "expected persist #{inspect(bad)} to be refused"
      end
    end

    test "the parsed map keys are atoms, so nothing downstream handles string keys" do
      assert {:ok, persist} = Messages.parse_persist(%{"ttl" => "3600"})
      assert Map.keys(persist) == [:ttl]
    end
  end

  describe "expires_at/1" do
    test "no ttl means no expiry" do
      assert Messages.expires_at(nil) == nil
    end

    test "a ttl in seconds lands that far from now" do
      expires_at = Messages.expires_at(3600)
      assert_in_delta NaiveDateTime.diff(expires_at, NaiveDateTime.utc_now()), 3600, 5
    end
  end

  def handle_telemetry(event, measures, metadata, pid: pid), do: send(pid, {:telemetry, event, measures, metadata})

  defp persist_and_wait(conn, tenant_id, topic, event, payload) do
    ref = make_ref()
    :ok = Messages.persist(conn, tenant_id, topic, event, payload, reply_to: {self(), ref})
    assert_receive {^ref, result}, 5_000
    result
  end

  defp plan_nodes(%{"Plans" => children} = plan), do: [plan | Enum.flat_map(children, &plan_nodes/1)]
  defp plan_nodes(plan), do: [plan]
end
