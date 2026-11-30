defmodule RealtimeWeb.RealtimeChannel.BroadcastHandlerTest do
  use Realtime.DataCase,
    async: true,
    parameterize: [%{serializer: Phoenix.Socket.V1.JSONSerializer}, %{serializer: RealtimeWeb.Socket.V2Serializer}]

  use Mimic

  setup :set_mimic_from_context

  import Ecto.Query, only: [from: 2]
  import Generators
  import ExUnit.CaptureLog
  import RealtimeWeb.RealtimeChannel.BroadcastHandler, only: [handle: 3]

  alias Ecto.UUID
  alias Realtime.Api.Message
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Authorization.Policies.PresencePolicies
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.Repo
  alias Realtime.TokenBucket
  alias RealtimeWeb.Endpoint
  alias RealtimeWeb.RealtimeChannel.BroadcastHandler
  alias RealtimeWeb.RequestMetrics

  @request_event RequestMetrics.event()

  setup [:initiate_tenant]

  @payload %{"event" => "test", "payload" => %{"a" => "b"}}
  # What the sender asks to persist travels in the frame metadata, so a persisting broadcast is
  # always the V2 user_broadcast_push shape.
  @persist_payload {"test", :json, ~s({"a":"b"}), %{"persist" => %{}}}

  defp handle_ack(payload, db_conn, socket) do
    assert {:deferred, socket} = handle(payload, db_conn, socket)
    assert_receive {{:persisted, ref}, result}, 1_000
    assert {:noreply, socket} = BroadcastHandler.handle_persisted(ref, result, socket)
    assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: status, payload: payload}}
    {status, payload, socket}
  end

  defmodule AckSerializer do
    def encode!(reply), do: {:ack_reply, reply}
  end

  describe "handle/3" do
    test "with write true policy, user is able to send message",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true}})

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_receive {:socket_push, :text, data}

        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end

      {:ok, %{avg: avg, bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      # 100 sent by the socket + 100 delivered to the test process subscribed via fastlane
      assert Enum.sum(buckets) == 200
      assert avg > 0
    end

    test "with write false policy, user is not able to send message", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: false}})

      for _ <- 1..100, reduce: socket do
        socket ->
          {:error, {:error, :unauthorized, _}, socket} = handle(%{}, db_conn, socket)
          socket
      end

      refute_received _any

      {:ok, %{avg: avg}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      assert avg == 0.0
    end

    @tag policies: [:authenticated_read_broadcast, :authenticated_write_broadcast]
    test "with nil policy but valid user, is able to send message",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic)

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_received {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end

      {:ok, %{avg: avg, bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      # 100 sent by the socket + 100 delivered to the test process subscribed via fastlane
      assert Enum.sum(buckets) == 200
      assert avg > 0.0
    end

    @tag policies: [:authenticated_read_matching_user_sub, :authenticated_write_matching_user_sub], sub: UUID.generate()
    test "with valid sub, is able to send message",
         %{topic: topic, tenant: tenant, db_conn: db_conn, sub: sub, serializer: serializer} do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}},
          claims: %{sub: sub}
        )

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_received {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end
    end

    @tag policies: [:authenticated_read_matching_user_sub, :authenticated_write_matching_user_sub], sub: UUID.generate()
    test "with invalid sub, is not able to send message", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}},
          claims: %{sub: UUID.generate()}
        )

      for _ <- 1..100, reduce: socket do
        socket ->
          {:error, {:error, :unauthorized, _}, socket} = handle(%{"a" => "b"}, db_conn, socket)
          socket
      end

      refute_receive {:socket_push, :text, _}, 120
    end

    @tag policies: [:read_matching_user_role, :write_matching_user_role], role: "anon"
    test "with valid role, is able to send message",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}},
          claims: %{role: "anon"}
        )

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_received {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end
    end

    @tag policies: [:read_matching_user_role, :write_matching_user_role], role: "anon"
    test "with invalid role, is not able to send message", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}},
          claims: %{role: "potato"}
        )

      for _ <- 1..100, reduce: socket do
        socket ->
          {:error, {:error, :rls_policy_error, _}, socket} =
            handle(%{"a" => "b"}, db_conn, socket)

          socket
      end

      refute_receive {:socket_push, :text, _}, 120
    end

    test "with nil policy and invalid user, won't send message", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket = socket_fixture(tenant, topic)

      for _ <- 1..100, reduce: socket do
        socket ->
          {:error, {:error, :unauthorized, _}, socket} = handle(%{}, db_conn, socket)
          socket
      end

      refute_received _any

      {:ok, %{avg: avg}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      assert avg == 0.0
    end

    @tag policies: [:authenticated_read_broadcast, :authenticated_write_broadcast]
    test "validation only runs once on nil and valid policies",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic)

      expect(Authorization, :get_write_authorizations, 1, fn conn, db_conn, auth_context, extensions ->
        assert extensions == [:broadcast]
        call_original(Authorization, :get_write_authorizations, [conn, db_conn, auth_context, extensions])
      end)

      reject(&Authorization.get_write_authorizations/4)

      socket =
        for _ <- 1..100, reduce: socket do
          socket ->
            {:ok, socket} = handle(@payload, db_conn, socket)
            socket
        end

      assert %Policies{
               broadcast: %BroadcastPolicies{write: true},
               presence: %PresencePolicies{write: nil}
             } = socket.assigns.policies

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_receive {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end
    end

    test "validation only runs once on nil and blocking policies", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket = socket_fixture(tenant, topic)

      expect(Authorization, :get_write_authorizations, 1, fn conn, db_conn, auth_context, extensions ->
        assert extensions == [:broadcast]
        call_original(Authorization, :get_write_authorizations, [conn, db_conn, auth_context, extensions])
      end)

      for _ <- 1..100, reduce: socket do
        socket ->
          {:error, {:error, :unauthorized, _}, socket} = handle(%{}, db_conn, socket)
          socket
      end

      refute_receive _, 100
    end

    test "no ack still sends message", %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true}},
          ack_broadcast: false
        )

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      Process.sleep(100)

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_received {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end
    end

    test "public channels are able to send messages",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_received {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end

      {:ok, %{avg: avg, bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      # 100 sent by the socket + 100 delivered to the test process subscribed via fastlane
      assert Enum.sum(buckets) == 200
      assert avg > 0.0
    end

    test "public channels are able to send messages and ack",
         %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      for _ <- 1..100, reduce: socket do
        socket ->
          {:ok, socket} = handle(@payload, db_conn, socket)
          socket
      end

      for _ <- 1..100 do
        topic = "realtime:#{topic}"
        assert_receive {:socket_push, :text, data}
        assert Jason.decode!(data) == message(serializer, topic, @payload)
      end

      {:ok, %{avg: avg, bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      # 100 sent by the socket + 100 delivered to the test process subscribed via fastlane
      assert Enum.sum(buckets) == 200
      assert avg > 0.0
    end

    test "V2 json UserBroadcastPush", %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      user_broadcast_payload = %{"a" => "b"}
      json_encoded_user_broadcast_payload = Jason.encode!(user_broadcast_payload)

      {:ok, _socket} =
        handle({"event123", :json, json_encoded_user_broadcast_payload, %{}}, db_conn, socket)

      topic = "realtime:#{topic}"
      assert_receive {:socket_push, code, data}

      if serializer == RealtimeWeb.Socket.V2Serializer do
        assert code == :binary

        assert data ==
                 <<
                   # user broadcast = 4
                   4::size(8),
                   # topic_size
                   byte_size(topic),
                   # user_event_size
                   byte_size("event123"),
                   # metadata_size
                   0,
                   # json encoding
                   1::size(8),
                   topic::binary,
                   "event123"
                 >> <> json_encoded_user_broadcast_payload
      else
        assert code == :text

        assert Jason.decode!(data) ==
                 message(serializer, topic, %{
                   "event" => "event123",
                   "payload" => user_broadcast_payload,
                   "type" => "broadcast"
                 })
      end
    end

    test "V2 binary UserBroadcastPush", %{topic: topic, tenant: tenant, db_conn: db_conn, serializer: serializer} do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      user_broadcast_payload = <<123, 456, 789>>

      {:ok, _socket} =
        handle({"event123", :binary, user_broadcast_payload, %{}}, db_conn, socket)

      topic = "realtime:#{topic}"

      if serializer == RealtimeWeb.Socket.V2Serializer do
        assert_receive {:socket_push, :binary, data}

        assert data ==
                 <<
                   # user broadcast = 4
                   4::size(8),
                   # topic_size
                   byte_size(topic),
                   # user_event_size
                   byte_size("event123"),
                   # metadata_size
                   0,
                   # binary encoding
                   0::size(8),
                   topic::binary,
                   "event123"
                 >> <> user_broadcast_payload
      else
        # Can't receive binary payloads on V1 serializer
        refute_receive {:socket_push, _code, _data}
      end
    end

    # The authorization errors that the catalog lists come back as they are. Any other error comes back as
    # unable_to_set_policies. The channel logs and replies with them.
    for {authorization_error, error} <- [
          {{:error, :increase_connection_pool}, {:error, :increase_connection_pool}},
          {{:error, :query_canceled, "canceled"}, {:error, :query_canceled, "canceled"}},
          {{:error, :missing_partition}, {:error, :missing_partition}},
          {{:error, :tenant_database_unavailable}, {:error, :tenant_database_unavailable}},
          {{:error, :something_unexpected}, {:error, :unable_to_set_policies, :something_unexpected}}
        ] do
      test "write authorization #{inspect(authorization_error)} returns #{inspect(error)}",
           %{topic: topic, tenant: tenant, db_conn: db_conn} do
        socket = socket_fixture(tenant, topic)

        stub(Authorization, :get_write_authorizations, fn _, _, _, _ -> unquote(Macro.escape(authorization_error)) end)

        assert {:error, unquote(Macro.escape(error)), _socket} = handle(%{}, db_conn, socket)
        refute_receive _, 100
      end
    end

    @tag policies: [:broken_write_presence]
    test "handle failing rls policy", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket = socket_fixture(tenant, topic)

      assert {:error, {:error, :rls_policy_error, %Postgrex.Error{}}, _socket} = handle(%{}, db_conn, socket)

      {:ok, %{avg: avg}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      assert avg == 0.0

      refute_receive _, 200
    end

    for {private?, channel} <- [{true, "private"}, {false, "public"}] do
      test "an oversized payload in a #{channel} channel returns payload_size_exceeded and is not sent",
           %{topic: topic, tenant: tenant, db_conn: db_conn} do
        socket =
          socket_fixture(tenant, topic,
            private?: unquote(private?),
            policies: %Policies{broadcast: %BroadcastPolicies{write: true}}
          )

        assert {:error, {:error, :payload_size_exceeded}, _} =
                 handle(
                   %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)},
                   if(unquote(private?), do: db_conn),
                   socket
                 )

        refute_receive {:socket_push, :text, _}, 120
      end
    end

    test "an oversized payload in a private channel still counts toward the tenant's rate", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true}})
      payload = %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)}

      for _ <- 1..3, reduce: socket do
        socket ->
          {:error, {:error, :payload_size_exceeded}, socket} =
            handle(payload, db_conn, socket)

          socket
      end

      # Authorization passed, so the attempt counts even though nothing was sent
      {:ok, %{bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      assert Enum.sum(buckets) == 3
    end

    test "an oversized payload in a public channel still counts toward the tenant's rate", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)
      payload = %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)}

      for _ <- 1..3, reduce: socket do
        socket ->
          {:error, {:error, :payload_size_exceeded}, socket} =
            handle(payload, db_conn, socket)

          socket
      end

      {:ok, %{bucket: buckets}} = RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant))
      assert Enum.sum(buckets) == 3
    end

    test "a denied write without ack is cached, so the next broadcast skips the check", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket = socket_fixture(tenant, topic, ack_broadcast: false)

      # Only the first broadcast may query the database. Mimic raises on a second call, so this fails
      # if the deny's policies are not carried on the returned socket.
      expect(Authorization, :get_write_authorizations, 1, fn conn, db_conn, auth_context, extension ->
        call_original(Authorization, :get_write_authorizations, [conn, db_conn, auth_context, extension])
      end)

      for _ <- 1..3, reduce: socket do
        socket ->
          {:error, {:error, :unauthorized, _}, socket} = handle(@payload, db_conn, socket)
          socket
      end
    end
  end

  # The channel logs and replies with the error. One row for each shape of the error.
  describe "handle/2 when the tenant database connection fails" do
    for connect_error <- [{:error, :tenant_database_unavailable}, {:error, :rpc_error, :timeout}] do
      @tag connect_error: connect_error
      test "#{inspect(connect_error)} is returned as it is", %{tenant: tenant, topic: topic, connect_error: error} do
        socket = socket_fixture(tenant, topic)
        stub(Connect, :lookup_or_start_connection, fn _ -> error end)

        assert {:error, ^error, ^socket} = BroadcastHandler.handle(%{}, socket)
      end
    end
  end

  describe "telemetry" do
    @tag policies: [:authenticated_read_broadcast, :authenticated_write_broadcast]
    test "a private broadcast emits the payload size and the write check with the tenant region",
         %{topic: topic, tenant: tenant, db_conn: db_conn} do
      payload_size = [:realtime, :tenants, :payload, :size]
      write_check = [:realtime, :tenants, :write_authorization_check]
      ref = :telemetry_test.attach_event_handlers(self(), [payload_size, write_check])
      external_id = tenant.external_id
      socket = socket_fixture(tenant, topic)

      {:ok, _socket} = handle(@payload, db_conn, socket)

      assert_receive {^write_check, ^ref, _, %{tenant: ^external_id, tenant_region: "us-east-1"}}

      assert_receive {^payload_size, ^ref, _,
                      %{tenant: ^external_id, tenant_region: "us-east-1", message_type: :broadcast}}
    end

    test "a public broadcast emits the payload size with the tenant region",
         %{topic: topic, tenant: tenant, db_conn: db_conn} do
      payload_size = [:realtime, :tenants, :payload, :size]
      ref = :telemetry_test.attach_event_handlers(self(), [payload_size])
      external_id = tenant.external_id
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      {:ok, _socket} = handle(@payload, db_conn, socket)

      assert_receive {^payload_size, ^ref, _,
                      %{tenant: ^external_id, tenant_region: "us-east-1", message_type: :broadcast}}
    end
  end

  describe "broadcast persistence" do
    test "broadcast authorized to persist is stored and acks with its id", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      assert {:ok, %{id: id}, _socket} = handle_ack(@persist_payload, db_conn, socket)
      expected_payload = @payload["payload"]

      # The deferred broadcast records its outcome when the result comes
      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :broadcast, transport: :ws, outcome: :success, reason: :none}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id}}

      assert {:ok,
              [
                %Message{
                  id: ^id,
                  topic: ^topic,
                  event: "test",
                  extension: :broadcast,
                  private: true,
                  payload: ^expected_payload,
                  skip_broadcast: true
                }
              ]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "messages with ack from one channel don't wait for each other, so they share a batch", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      tenant_id = tenant.external_id
      flush = [:realtime, :tenants, :persist, :flush]
      telemetry_ref = :telemetry_test.attach_event_handlers(self(), [flush])

      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
        )

      socket =
        for _ <- 1..3, reduce: socket do
          socket ->
            assert {:deferred, socket} = handle(@persist_payload, db_conn, socket)
            socket
        end

      for _ <- 1..3, reduce: socket do
        socket ->
          assert_receive {{:persisted, ref}, {:ok, _id} = result}, 1_000
          assert {:noreply, socket} = BroadcastHandler.handle_persisted(ref, result, socket)
          assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: :ok, payload: %{id: _}}}
          socket
      end

      assert_receive {^flush, ^telemetry_ref, %{count: 1}, %{tenant: ^tenant_id}}
      assert_receive {^flush, ^telemetry_ref, %{count: 2}, %{tenant: ^tenant_id}}
      assert {:ok, [_, _, _]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "broadcast persisted without a ttl is stored with no expiry, so the retention applies", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      assert {:ok, %{id: id}, _socket} = handle_ack(@persist_payload, db_conn, socket)
      assert {:ok, [%Message{id: ^id, expires_at: nil}]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "broadcast without ack does not wait for the message to be persisted", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: false,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      assert {:ok, _socket} = handle(@persist_payload, db_conn, socket)

      assert_eventually(
        {:ok, [%Message{topic: ^topic, event: "test", skip_broadcast: true}]} =
          Repo.all(db_conn, messages_for(topic), Message)
      )
    end

    test "V2 json user broadcast authorized to persist stores the user payload", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      v2_payload = {"event123", :json, Jason.encode!(%{"a" => "b"}), %{"persist" => %{}}}

      assert {:ok, %{id: id}, _socket} = handle_ack(v2_payload, db_conn, socket)

      assert {:ok,
              [
                %Message{
                  id: ^id,
                  topic: ^topic,
                  event: "event123",
                  extension: :broadcast,
                  private: true,
                  payload: %{"a" => "b"},
                  skip_broadcast: true
                }
              ]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "V2 json user broadcast with an invalid user payload is not persisted, acks the error, and dropped for V1",
         %{
           topic: topic,
           tenant: tenant,
           db_conn: db_conn,
           serializer: serializer
         } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      v2_payload = {"event123", :json, "not json at all", %{"persist" => %{}}}

      log =
        capture_log(fn ->
          assert {:error, %{error: :persistence_failed}, _socket} = handle_ack(v2_payload, db_conn, socket)
        end)

      case serializer do
        # V1 rejects it
        Phoenix.Socket.V1.JSONSerializer -> refute_receive {:socket_push, _encoding, _data}
        RealtimeWeb.Socket.V2Serializer -> assert_receive {:socket_push, _encoding, _data}
      end

      assert log =~ "UnableToPersistMessage"
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "V2 binary user broadcast authorized to persist is stored as binary_payload", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      binary = <<0, 1, 2, 3>>

      assert {:ok, %{id: id}, _socket} =
               handle_ack({"event123", :binary, binary, %{"persist" => %{}}}, db_conn, socket)

      assert {:ok,
              [
                %Message{
                  id: ^id,
                  event: "event123",
                  payload: nil,
                  binary_payload: ^binary,
                  extension: :broadcast,
                  private: true,
                  skip_broadcast: true
                }
              ]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "a map frame is delivered and not persisted", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      # A map frame carries no metadata, so nothing asks to persist and it is never attempted.
      assert {:ok, _socket} = handle(%{"no" => "event or payload"}, db_conn, socket)
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "persistence failure still delivers the broadcast and acks the error", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      # Valid JSON that jsonb refuses, so the insert fails.
      payload = {"test", :json, ~s({"a":"\\u0000"}), %{"persist" => %{}}}

      assert {:error, %{error: :persistence_failed}, _socket} = handle_ack(payload, db_conn, socket)

      assert_receive {:socket_push, _encoding, _data}
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)

      assert_received {@request_event, ^request_ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :broadcast,
                         outcome: :upstream_failure,
                         reason: :persistence_failed
                       }}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id}}
    end

    test "a result after the ack timeout sends no reply and records nothing more", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
        )

      assert {:deferred, socket} = handle(@persist_payload, db_conn, socket)
      [ref] = Map.keys(socket.assigns.pending_acks)

      # The timeout comes before the result, as when the write takes longer than the ack timeout
      assert {:noreply, socket} = BroadcastHandler.handle_persisted(ref, {:error, :persistence_timeout}, socket)
      assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: :error, payload: %{error: :persistence_timeout}}}

      assert_received {@request_event, ^request_ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :broadcast,
                         outcome: :upstream_failure,
                         reason: :persistence_timeout
                       }}

      assert_receive {{:persisted, ^ref}, {:ok, _id} = result}, 1_000
      assert {:noreply, socket} = BroadcastHandler.handle_persisted(ref, result, socket)

      assert socket.assigns.pending_acks == %{}
      refute_received {:ack_reply, _}
      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id}}
    end

    test "broadcast without a persistence policy is sent, not stored, and acks the error", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: false}
          }
        )

      assert {:error, {:error, :persistence_unauthorized}, _socket} = handle(@persist_payload, db_conn, socket)

      assert_receive {:socket_push, _encoding, _data}
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "broadcast without a persistence policy and without ack is sent with no reply", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: false,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: false}
          }
        )

      assert {:ok, _socket} = handle(@persist_payload, db_conn, socket)

      assert_receive {:socket_push, _encoding, _data}
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "a socket over its cap acks persistence_rate_limit", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      socket = over_cap_socket(tenant, topic)

      assert {:error, {:error, :persistence_rate_limit}, _socket} = handle(@persist_payload, db_conn, socket)
    end

    test "a socket over its cap still delivers the broadcast", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      handle(@persist_payload, db_conn, over_cap_socket(tenant, topic))

      assert_receive {:socket_push, _encoding, _data}
    end

    test "a socket over its cap stores nothing", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}

      handle(@persist_payload, db_conn, over_cap_socket(tenant, topic))

      # Written after any earlier message, so the read below would see one
      assert {:ok, %{id: id}, _socket} =
               handle_ack(@persist_payload, db_conn, socket_fixture(tenant, topic, policies: policies))

      assert {:ok, [%Message{id: ^id}]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "a message over the cap counts as dropped", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      tenant_id = tenant.external_id
      dropped = [:realtime, :tenants, :persist, :dropped]
      telemetry_ref = :telemetry_test.attach_event_handlers(self(), [dropped])

      handle(@persist_payload, db_conn, over_cap_socket(tenant, topic))

      assert_receive {^dropped, ^telemetry_ref, %{count: 1}, %{tenant: ^tenant_id, reason: :persistence_rate_limit}}
    end

    test "channels of one socket share its cap", %{tenant: tenant, db_conn: db_conn} do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
      bucket = TokenBucket.per_second(1, 1)
      first = socket_fixture(tenant, random_string(), policies: policies, persist_bucket: bucket)
      second = socket_fixture(tenant, random_string(), policies: policies, persist_bucket: bucket)

      assert {:ok, %{id: _}, _socket} = handle_ack(@persist_payload, db_conn, first)

      assert {:error, {:error, :persistence_rate_limit}, _socket} = handle(@persist_payload, db_conn, second)
    end

    test "a socket over its cap does not limit another socket", %{tenant: tenant, db_conn: db_conn} do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
      over_cap = over_cap_socket(tenant, random_string())
      other = socket_fixture(tenant, random_string(), policies: policies)

      assert {:error, {:error, :persistence_rate_limit}, _socket} = handle(@persist_payload, db_conn, over_cap)

      assert {:ok, %{id: _}, _socket} = handle_ack(@persist_payload, db_conn, other)
    end

    test "without ack, messages over the cap are reported once per interval", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        for _ <- 1..2, reduce: over_cap_socket(tenant, topic, ack_broadcast: false) do
          socket ->
            assert {:error, {:error, :persistence_rate_limit}, socket} = handle(@persist_payload, db_conn, socket)
            socket
        end

      assert_receive :report_persist_rate_limited, 2_000
      refute_receive :report_persist_rate_limited, 100

      log = capture_log(fn -> assert {:noreply, _socket} = BroadcastHandler.report_rate_limited(socket) end)

      assert log =~ "PersistenceLimitReached: 2 messages were broadcast but not persisted: persistence_rate_limit"
    end

    test "a message that is not persisted takes nothing from the cap", %{topic: topic, tenant: tenant, db_conn: db_conn} do
      bucket = TokenBucket.per_second(1, 1)

      denied =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: false}},
          persist_bucket: bucket
        )

      assert {:error, {:error, :persistence_unauthorized}, _socket} = handle(@persist_payload, db_conn, denied)

      allowed =
        socket_fixture(tenant, topic,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}},
          persist_bucket: bucket
        )

      assert {:ok, allowed} = handle({"test", :json, ~s({"a":"b"}), %{}}, db_conn, allowed)
      assert {:ok, %{id: _}, _socket} = handle_ack(@persist_payload, db_conn, allowed)
    end

    test "broadcast with an invalid ttl is refused, not sent, and not stored", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          policies: %Policies{
            broadcast: %BroadcastPolicies{write: true, persist: true}
          }
        )

      payload = {"test", :json, ~s({"a":"b"}), %{"persist" => %{"ttl" => 0}}}

      assert {:error, {:error, :persistence_invalid_ttl}, _socket} = handle(payload, db_conn, socket)

      refute_receive {:socket_push, _encoding, _data}
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "unauthorized private broadcast is not stored", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: false}})

      assert {:error, {:error, :unauthorized, _}, _socket} = handle(@persist_payload, db_conn, socket)

      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "public channel broadcasts and acks but is not stored", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      assert {:ok, _socket} = handle(@payload, nil, socket)

      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "public channel without a database connection still broadcasts and acks", %{
      topic: topic,
      tenant: tenant
    } do
      socket = socket_fixture(tenant, topic, private?: false, policies: nil)

      assert {:ok, _socket} = handle(@payload, nil, socket)
    end
  end

  describe "per-message persistence" do
    @persist_off {"test", :json, ~s({"a":"b"}), %{}}

    test "a later message can opt out after an earlier one opted in", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
        )

      assert {:ok, %{id: id}, socket} = handle_ack(@persist_payload, db_conn, socket)
      assert {:ok, _socket} = handle(@persist_off, db_conn, socket)

      assert {:ok, [%Message{id: ^id}]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "a later message can opt in after an earlier one opted out", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
        )

      assert {:ok, socket} = handle(@persist_off, db_conn, socket)
      assert {:ok, %{id: id}, _socket} = handle_ack(@persist_payload, db_conn, socket)

      assert {:ok, [%Message{id: ^id}]} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "asking to persist without an authorizing policy stores nothing", %{
      topic: topic,
      tenant: tenant,
      db_conn: db_conn
    } do
      socket =
        socket_fixture(tenant, topic,
          ack_broadcast: true,
          policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: false}}
        )

      assert {:error, {:error, :persistence_unauthorized}, _socket} = handle(@persist_payload, db_conn, socket)

      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end
  end

  describe "extensions_to_probe/2" do
    test "probes broadcast when the write policy is unchecked" do
      assert [:broadcast] = BroadcastHandler.extensions_to_probe(%Policies{}, nil)
    end

    test "probes both when the message asks to persist and neither is checked" do
      assert [:broadcast, :persistence] = BroadcastHandler.extensions_to_probe(%Policies{}, %{ttl: 3600})
    end

    test "does not probe persistence when the message does not ask" do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true}}
      assert [] = BroadcastHandler.extensions_to_probe(policies, nil)
    end

    test "probes only persistence when write is already known" do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true}}
      assert [:persistence] = BroadcastHandler.extensions_to_probe(policies, %{ttl: 3600})
    end

    test "a cached denial is not probed again" do
      policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: false}}
      assert [] = BroadcastHandler.extensions_to_probe(policies, %{ttl: 3600})
    end
  end

  describe "persist_option/1" do
    test "reads persist from the frame metadata" do
      assert BroadcastHandler.persist_option({"e", :json, "{}", %{"persist" => true}}) == true
      assert BroadcastHandler.persist_option({"e", :json, "{}", %{"persist" => %{"ttl" => 60}}}) == %{"ttl" => 60}
    end

    test "metadata without a persist key means nil" do
      assert BroadcastHandler.persist_option({"e", :json, "{}", %{}}) == nil
    end

    test "the map form of a broadcast carries no metadata, so it means nil" do
      assert BroadcastHandler.persist_option(%{"event" => "e", "payload" => %{}}) == nil
    end
  end

  describe "persist?/2" do
    test "requires both a request to save and an authorizing policy" do
      allowed = %Policies{broadcast: %BroadcastPolicies{persist: true}}
      denied = %Policies{broadcast: %BroadcastPolicies{persist: false}}
      unchecked = %Policies{broadcast: %BroadcastPolicies{persist: nil}}
      asked = %{ttl: 3600}

      assert BroadcastHandler.persist?(allowed, asked)
      refute BroadcastHandler.persist?(allowed, nil)
      refute BroadcastHandler.persist?(denied, asked)
      refute BroadcastHandler.persist?(unchecked, asked)
    end
  end

  defp initiate_tenant(context) do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)

    rate = Tenants.events_per_second_rate(tenant)
    RateCounter.new(rate, tick: 100)

    {:ok, db_conn} = Connect.lookup_or_start_connection(tenant.external_id)
    assert Connect.ready?(tenant.external_id)

    topic = random_string()
    # Simulate fastlane
    sender =
      RealtimeWeb.RealtimeChannel.FastlaneSender.sender(
        self(),
        context.serializer,
        "realtime:#{topic}",
        :warning,
        "tenant_id"
      )

    Endpoint.subscribe("realtime:#{topic}", sender: sender)

    if policies = context[:policies] do
      sub = context[:sub]
      role = context[:role]
      create_rls_policies(db_conn, policies, %{topic: topic, sub: sub, role: role})
    end

    %{tenant: tenant, topic: topic, db_conn: db_conn}
  end

  defp socket_fixture(tenant, topic, opts \\ []) do
    policies = Keyword.get(opts, :policies, %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}})
    ack_broadcast = Keyword.get(opts, :ack_broadcast, true)
    private? = Keyword.get(opts, :private?, true)

    default_claims = %{sub: UUID.generate(), role: "authenticated", exp: Joken.current_time() + 1_000}
    claims = Keyword.get(opts, :claims, %{})
    claims = Map.merge(default_claims, claims)

    signer = Joken.Signer.create("HS256", "secret")
    jwt = Joken.generate_and_sign!(%{}, claims, signer)

    authorization_context =
      Authorization.build_authorization_params(%{
        tenant_id: tenant.external_id,
        topic: topic,
        jwt: jwt,
        claims: claims,
        headers: [{"header-1", "value-1"}],
        role: claims.role,
        sub: claims.sub,
        tenant_region: Realtime.Telemetry.tenant_region(tenant)
      })

    tenant_topic = "realtime:#{topic}"
    self_broadcast = true

    %Phoenix.Socket{
      joined: true,
      ref: "1",
      join_ref: "1",
      topic: tenant_topic,
      transport_pid: self(),
      serializer: AckSerializer,
      assigns: %{
        tenant_topic: tenant_topic,
        ack_broadcast: ack_broadcast,
        self_broadcast: self_broadcast,
        policies: policies,
        authorization_context: authorization_context,
        private?: private?,
        tenant: tenant.external_id,
        tenant_region: Realtime.Telemetry.tenant_region(tenant)
      },
      private: %{persist_bucket: Keyword.get_lazy(opts, :persist_bucket, fn -> TokenBucket.per_second(500, 50) end)}
    }
  end

  defp over_cap_socket(tenant, topic, opts \\ []) do
    bucket = TokenBucket.per_second(1, 1)
    :ok = TokenBucket.take(bucket)
    policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}
    socket_fixture(tenant, topic, [policies: policies, persist_bucket: bucket] ++ opts)
  end

  defp message(RealtimeWeb.Socket.V2Serializer, topic, payload), do: [nil, nil, topic, "broadcast", payload]

  defp message(Phoenix.Socket.V1.JSONSerializer, topic, payload) do
    %{"event" => "broadcast", "payload" => payload, "ref" => nil, "topic" => topic}
  end

  defp messages_for(topic), do: from(m in Message, where: m.topic == ^topic)
end
