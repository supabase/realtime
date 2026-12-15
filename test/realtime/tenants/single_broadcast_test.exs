defmodule Realtime.Tenants.SingleBroadcastTest do
  use RealtimeWeb.ConnCase, async: true
  use Mimic

  setup :set_mimic_from_context

  import Ecto.Query, only: [from: 2]

  alias Realtime.Api.Message
  alias Realtime.Database
  alias Realtime.GenCounter
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.SingleBroadcast
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.Repo

  alias RealtimeWeb.TenantBroadcaster
  alias RealtimeWeb.Socket.UserBroadcast

  setup_all do
    tenant = TestTenantDb.checkout_tenant_unboxed(run_migrations: true)
    Realtime.Tenants.Cache.update_cache(tenant)
    {:ok, tenant: tenant}
  end

  describe "JSON public message broadcasting" do
    test "broadcasts JSON public message successfully", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()
      tenant_topic = Tenants.tenant_topic(tenant.external_id, topic)
      event = "test-event"
      payload = %{"text" => "hello", "user" => "alice"}

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, broadcast, _ ->
        assert %UserBroadcast{
                 topic: ^tenant_topic,
                 user_event: ^event,
                 user_payload: json,
                 user_payload_encoding: :json,
                 metadata: nil
               } = broadcast

        assert IO.iodata_to_binary(json) == Jason.encode!(payload)

        :ok
      end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, event, payload, :json)
    end

    test "public messages do not have private prefix in topic", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, tenant_topic, _, _ ->
        refute String.contains?(tenant_topic, "-private")
        :ok
      end)

      assert :ok =
               broadcast(%Authorization{}, tenant, topic, "event", %{"data" => "test"}, :json)
    end

    test "JSON payload can be empty map", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, "event", %{}, :json)
    end
  end

  describe "Binary public message broadcasting" do
    test "broadcasts binary message successfully", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()
      tenant_topic = Tenants.tenant_topic(tenant.external_id, topic)
      event = "binary-event"
      binary = <<1, 2, 3, 4, 5>>

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, broadcast, _ ->
        assert %UserBroadcast{
                 topic: ^tenant_topic,
                 user_event: ^event,
                 user_payload: ^binary,
                 user_payload_encoding: :binary,
                 metadata: nil
               } = broadcast

        :ok
      end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, event, binary, :binary)
    end

    test "binary payload can be empty", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, "event", <<>>, :binary)
    end

    test "handles large binary payloads within limit", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()
      # Create binary well under the limit to account for erlang term overhead
      # The max is in KB (1000 bytes per KB), plus 500 byte padding
      binary = :crypto.strong_rand_bytes(tenant.max_payload_size_in_kb * 1000 - 100)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, "event", binary, :binary)
    end
  end

  describe "JSON private message authorization" do
    test "broadcasts private JSON message with valid authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"
      payload = %{"secret" => "data"}

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, tenant_topic, _, _ ->
        assert String.contains?(tenant_topic, "-private")
        :ok
      end)

      assert :ok = broadcast(auth_params, tenant, topic, "event", payload, :json, private: true)
    end

    test "skips private JSON message without authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "anon"

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: false}}}
      end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {:error, :forbidden, "Unauthorized"} =
               broadcast(auth_params, tenant, topic, "event", %{"data" => "test"}, :json, private: true)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "Binary private message authorization" do
    test "broadcasts private binary message with valid authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"
      binary = <<255, 254, 253>>

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, tenant_topic, broadcast, _ ->
        assert String.contains?(tenant_topic, "-private")

        assert %UserBroadcast{
                 user_payload: ^binary,
                 user_payload_encoding: :binary
               } = broadcast

        :ok
      end)

      assert :ok = broadcast(auth_params, tenant, topic, "event", binary, :binary, private: true)
    end

    test "skips private binary message without authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "anon"

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: false}}}
      end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {:error, :forbidden, "Unauthorized"} =
               broadcast(auth_params, tenant, topic, "event", <<1, 2, 3>>, :binary, private: true)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "message validation" do
    test "returns changeset error when topic is empty", %{tenant: tenant} do
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, "", "event", %{"data" => "test"}, :json)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end

    test "returns changeset error when event is empty", %{tenant: tenant} do
      topic = random_string()
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "", %{"data" => "test"}, :json)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end

    test "JSON payload can be null", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, broadcast, _ ->
        assert %UserBroadcast{user_payload: json, user_payload_encoding: :json} = broadcast
        assert IO.iodata_to_binary(json) == "null"
        :ok
      end)

      assert :ok = broadcast(%Authorization{}, tenant, topic, "event", nil, :json)
    end

    test "returns changeset error when binary payload is nil", %{tenant: tenant} do
      topic = random_string()
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "event", nil, :binary)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end
  end

  describe "suspended tenant" do
    test "does not broadcast when tenant is suspended", %{tenant: tenant} do
      tenant = %{tenant | suspend: true}
      topic = random_string()
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "event", %{"data" => "test"}, :json)
      assert {:error, :forbidden, "Tenant is suspended"} = result
      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "private-only tenant" do
    test "refuses a public message before it counts", %{tenant: tenant} do
      tenant = %{tenant | private_only: true}
      reject(&GenCounter.add/1)
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {{:error, :forbidden, "This project only allows private channels"}, {:rejected, :private_only}} =
               SingleBroadcast.broadcast(%Authorization{}, tenant, random_string(), "event", %{"a" => "b"}, :json)
    end

    test "broadcasts a permitted private message", %{tenant: tenant} do
      tenant = %{tenant | private_only: true}
      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      auth_params = %Authorization{tenant_id: tenant.external_id, role: "authenticated"}

      assert :ok = broadcast(auth_params, tenant, random_string(), "event", %{"a" => "b"}, :json, private: true)
    end
  end

  describe "rate limiting" do
    test "rejects broadcast when rate limit is exceeded", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      topic = random_string()

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate -> {:ok, %RateCounter{avg: tenant.max_events_per_second + 1}} end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "event", %{"data" => "test"}, :json)
      assert {:error, :too_many_requests, "You have exceeded your rate limit"} = result
    end

    test "allows broadcast at rate limit boundary", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      current_rate = tenant.max_events_per_second - 1

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate ->
        {:ok, %RateCounter{avg: current_rate}}
      end)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert :ok =
               broadcast(
                 %Authorization{},
                 tenant,
                 random_string(),
                 "event",
                 %{"data" => "test"},
                 :json
               )
    end

    test "rejects JSON payload when size exceeds tenant limit", %{tenant: tenant} do
      topic = random_string()
      large_payload = %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)}

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "event", large_payload, :json)

      assert {:error, %Ecto.Changeset{valid?: false, errors: errors}} = result
      assert {:payload, {"Payload size exceeds tenant limit", [validation: :payload_size]}} in errors
    end

    test "rejects binary payload when size exceeds tenant limit", %{tenant: tenant} do
      topic = random_string()
      large_binary = :crypto.strong_rand_bytes(tenant.max_payload_size_in_kb * 1024 + 1)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(%Authorization{}, tenant, topic, "event", large_binary, :binary)

      assert {:error, %Ecto.Changeset{valid?: false, errors: errors}} = result
      assert {:payload, {"Payload size exceeds tenant limit", [validation: :payload_size]}} in errors
    end
  end

  describe "error handling" do
    test "database connection errors for private messages returns error", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      events_per_second_rate = Tenants.events_per_second_rate(tenant)

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate -> {:ok, %RateCounter{avg: 0}} end)

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :tenant_database_unavailable} end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {:error, :unprocessable_entity, "Tenant database unavailable"} =
               broadcast(auth_params, tenant, topic, "event", %{"data" => "test"}, :json, private: true)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "message persistence" do
    setup %{tenant: tenant} do
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
      Tenants.create_messages_partitions(db_conn)

      sub = random_string()
      role = "authenticated"

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      %{db_conn: db_conn, auth_params: auth_params}
    end

    test "stores the message when authorized to persist", %{
      tenant: tenant,
      db_conn: db_conn,
      auth_params: auth_params
    } do
      topic = random_string()
      payload = %{"text" => "hello"}

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast, :persistence] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}}
      end)

      assert :ok =
               broadcast(auth_params, tenant, topic, "event", payload, :json,
                 private: true,
                 persist: %{ttl: 3600}
               )

      assert_eventually(
        {:ok,
         [
           %Message{
             topic: ^topic,
             event: "event",
             payload: ^payload,
             extension: :broadcast,
             private: true,
             skip_broadcast: true
           }
         ]} =
          Repo.all(db_conn, messages_for(topic), Message)
      )
    end

    test "broadcasts a persisted message with the id it is stored with", %{
      tenant: tenant,
      db_conn: db_conn,
      auth_params: auth_params
    } do
      topic = random_string()
      test_pid = self()

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, broadcast, _ -> send(test_pid, {:broadcast, broadcast}) end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast, :persistence] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}}
      end)

      assert :ok =
               broadcast(auth_params, tenant, topic, "event", %{"text" => "hello"}, :json,
                 private: true,
                 persist: %{ttl: 3600}
               )

      assert_receive {:broadcast, %UserBroadcast{metadata: %{"id" => id}}}
      assert_eventually({:ok, [%Message{id: ^id}]} = Repo.all(db_conn, messages_for(topic), Message))
    end

    test "does not store the message without a persistence policy", %{
      tenant: tenant,
      db_conn: db_conn,
      auth_params: auth_params
    } do
      topic = random_string()

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast, :persistence] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: false}}}
      end)

      assert :ok =
               broadcast(auth_params, tenant, topic, "event", %{"a" => "b"}, :json,
                 private: true,
                 persist: %{ttl: 3600}
               )

      # The policy denies persistence, so no task is spawned and there is nothing to wait for here
      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "does not store when the request does not ask to persist", %{
      tenant: tenant,
      db_conn: db_conn,
      auth_params: auth_params
    } do
      topic = random_string()

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}}
      end)

      assert :ok = broadcast(auth_params, tenant, topic, "event", %{"a" => "b"}, :json, private: true)

      assert {:ok, []} = Repo.all(db_conn, messages_for(topic), Message)
    end

    test "rejects persisting a public broadcast", %{tenant: tenant, auth_params: auth_params} do
      topic = random_string()

      assert {:error, %Ecto.Changeset{errors: errors}} =
               broadcast(auth_params, tenant, topic, "event", %{"a" => "b"}, :json, persist: %{ttl: 3600})

      assert {:persist, {"can only be used on private channels", []}} in errors
    end

    test "stores binary messages as binary_payload", %{tenant: tenant, db_conn: db_conn, auth_params: auth_params} do
      topic = random_string()
      binary = <<0, 1, 2>>

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast, :persistence] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}}
      end)

      assert :ok =
               broadcast(auth_params, tenant, topic, "event", binary, :binary,
                 private: true,
                 persist: %{ttl: 3600}
               )

      assert_eventually(
        {:ok,
         [
           %Message{
             topic: ^topic,
             event: "event",
             payload: nil,
             binary_payload: ^binary,
             extension: :broadcast,
             private: true,
             skip_broadcast: true
           }
         ]} =
          Repo.all(db_conn, messages_for(topic), Message)
      )
    end
  end

  describe "integration with RLS policies" do
    setup %{tenant: tenant} do
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
      %{db_conn: db_conn}
    end

    test "broadcasts private JSON message when RLS policy allows", %{tenant: tenant, db_conn: db_conn} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      create_rls_policies(db_conn, [:authenticated_write_broadcast], %{topic: topic})

      auth_params =
        Authorization.build_authorization_params(%{
          tenant_id: tenant.external_id,
          headers: [{"header-1", "value-1"}],
          claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
          role: role,
          sub: sub
        })

      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      broadcast_events_key = Tenants.events_per_second_key(tenant)

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn
        ^events_per_second_rate -> {:ok, %RateCounter{avg: 0}}
        _ -> {:ok, %RateCounter{avg: 0}}
      end)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)

      expect(Authorization, :get_write_authorizations, fn _, _, [:broadcast] ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert :ok =
               broadcast(auth_params, tenant, topic, "event", %{"secret" => "data"}, :json, private: true)
    end
  end

  describe "outcome" do
    test "a public message is a success", %{tenant: tenant} do
      expect(GenCounter, :add, fn _ -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)

      assert {:ok, :success} =
               SingleBroadcast.broadcast(%Authorization{}, tenant, random_string(), "event", %{"a" => "b"}, :json)
    end

    test "an invalid message is rejected as an invalid request", %{tenant: tenant} do
      assert {{:error, %Ecto.Changeset{valid?: false}}, {:rejected, :invalid_request}} =
               SingleBroadcast.broadcast(%Authorization{}, tenant, "", "event", %{"a" => "b"}, :json)
    end

    test "an oversized payload is rejected, even when the message has another error", %{tenant: tenant} do
      payload = %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)}

      assert {{:error, %Ecto.Changeset{}}, {:rejected, :payload_size_exceeded}} =
               SingleBroadcast.broadcast(%Authorization{}, tenant, random_string(), "event", payload, :json,
                 persist: true
               )
    end

    test "a suspended tenant is rejected", %{tenant: tenant} do
      assert {{:error, :forbidden, "Tenant is suspended"}, {:rejected, :tenant_suspended}} =
               SingleBroadcast.broadcast(
                 %Authorization{},
                 %{tenant | suspend: true},
                 random_string(),
                 "event",
                 %{"a" => "b"},
                 :json
               )
    end
  end

  # SingleBroadcast.broadcast/7 returns {result, outcome}. Most tests here are about the result, so they
  # go through this. The "outcome" tests call SingleBroadcast directly.
  defp broadcast(auth_params, tenant, topic, event, payload, content_type, opts \\ []) do
    {result, _outcome} = SingleBroadcast.broadcast(auth_params, tenant, topic, event, payload, content_type, opts)
    result
  end

  defp messages_for(topic), do: from(m in Message, where: m.topic == ^topic)
end
