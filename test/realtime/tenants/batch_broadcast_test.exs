defmodule Realtime.Tenants.BatchBroadcastTest do
  use RealtimeWeb.ConnCase, async: true
  use Mimic

  setup :set_mimic_from_context

  import Ecto.Query, only: [from: 2]

  alias Realtime.Api.Message
  alias Realtime.Database
  alias Realtime.GenCounter
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.BatchBroadcast
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.Repo

  alias RealtimeWeb.TenantBroadcaster

  setup_all do
    tenant = TestTenantDb.checkout_tenant_unboxed(run_migrations: true)
    Realtime.Tenants.Cache.update_cache(tenant)
    {:ok, tenant: tenant}
  end

  describe "public message broadcasting" do
    test "broadcasts multiple public messages successfully", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic1 = random_string()
      topic2 = random_string()

      messages = %{
        messages: [
          %{topic: topic1, payload: %{"data" => "test1"}, event: "event1"},
          %{topic: topic2, payload: %{"data" => "test2"}, event: "event2"},
          %{topic: topic1, payload: %{"data" => "test3"}, event: "event3"}
        ]
      }

      expect(GenCounter, :add, 3, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, 3, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(nil, tenant, messages, false)
    end

    test "public messages do not have private prefix in topic", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      messages = %{
        messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1"}]
      }

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, topic, _, _ ->
        refute String.contains?(topic, "-private")
      end)

      assert :ok = broadcast(nil, tenant, messages, false)
    end
  end

  describe "message ID metadata" do
    test "includes message ID in metadata when provided", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      messages = %{
        messages: [%{id: "msg-123", topic: topic, payload: %{"data" => "test"}, event: "event1"}]
      }

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, broadcast, _ ->
        assert %Phoenix.Socket.Broadcast{
                 payload: %{
                   "payload" => %{"data" => "test"},
                   "event" => "event1",
                   "type" => "broadcast",
                   "meta" => %{"id" => "msg-123"}
                 }
               } = broadcast
      end)

      assert :ok = broadcast(nil, tenant, messages, false)
    end
  end

  describe "super user broadcasting" do
    test "bypasses authorization for private messages with super_user flag", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic1 = random_string()
      topic2 = random_string()

      messages = %{
        messages: [
          %{topic: topic1, payload: %{"data" => "test1"}, event: "event1", private: true},
          %{topic: topic2, payload: %{"data" => "test2"}, event: "event2", private: true}
        ]
      }

      expect(GenCounter, :add, 2, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, 2, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(nil, tenant, messages, true)
    end

    test "private messages have private prefix in topic", %{tenant: tenant} do
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      topic = random_string()

      messages = %{
        messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1", private: true}]
      }

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, topic, _, _ ->
        assert String.contains?(topic, "-private")
      end)

      assert :ok = broadcast(nil, tenant, messages, true)
    end
  end

  describe "private message authorization" do
    test "broadcasts private messages with valid authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      auth_params = %{
        tenant_id: tenant.external_id,
        topic: topic,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      messages = %{messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1", private: true}]}

      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, 1, fn ^broadcast_events_key -> :ok end)

      Authorization
      |> expect(:build_authorization_params, fn params -> params end)
      |> expect(:get_write_authorizations, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, 1, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(auth_params, tenant, messages, false)
    end

    test "skips private messages without authorization", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "anon"

      auth_params = %{
        tenant_id: tenant.external_id,
        topic: topic,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      Authorization
      |> expect(:build_authorization_params, 1, fn params -> params end)
      |> expect(:get_write_authorizations, 1, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: false}}}
      end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      messages = %{
        messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1", private: true}]
      }

      assert :ok = broadcast(auth_params, tenant, messages, false)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end

    test "broadcasts only authorized topics in mixed authorization batch", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      auth_params = %{
        tenant_id: tenant.external_id,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      messages = %{
        messages: [
          %{topic: topic, payload: %{"data" => "test1"}, event: "event1", private: true},
          %{topic: random_string(), payload: %{"data" => "test2"}, event: "event2", private: true}
        ]
      }

      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)

      Authorization
      |> expect(:build_authorization_params, 2, fn params -> params end)
      |> expect(:get_write_authorizations, 2, fn
        _, %{topic: ^topic}, :broadcast -> {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
        _, _, :broadcast -> {:ok, %Policies{broadcast: %BroadcastPolicies{write: false}}}
      end)

      # Only one topic will actually be broadcasted
      expect(TenantBroadcaster, :pubsub_broadcast, 1, fn _, _, %Phoenix.Socket.Broadcast{topic: ^topic}, _ ->
        :ok
      end)

      assert :ok = broadcast(auth_params, tenant, messages, false)
    end

    test "groups messages by topic and checks authorization once per topic", %{tenant: tenant} do
      topic_1 = random_string()
      topic_2 = random_string()
      sub = random_string()
      role = "authenticated"

      auth_params = %{
        tenant_id: tenant.external_id,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      messages = %{
        messages: [
          %{topic: topic_1, payload: %{"data" => "test1"}, event: "event1", private: true},
          %{topic: topic_2, payload: %{"data" => "test2"}, event: "event2", private: true},
          %{topic: topic_1, payload: %{"data" => "test3"}, event: "event3", private: true}
        ]
      }

      broadcast_events_key = Tenants.events_per_second_key(tenant)

      expect(GenCounter, :add, 3, fn ^broadcast_events_key -> :ok end)

      Authorization
      |> expect(:build_authorization_params, 2, fn params -> params end)
      |> expect(:get_write_authorizations, 2, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, 3, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(auth_params, tenant, messages, false)
    end

    test "handles missing auth params for private messages", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate -> {:ok, %RateCounter{avg: 0}} end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)
      reject(&Connect.lookup_or_start_connection/1)

      messages = %{
        messages: [%{topic: "topic1", payload: %{"data" => "test"}, event: "event1", private: true}]
      }

      assert :ok = broadcast(nil, tenant, messages, false)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "telemetry" do
    setup %{tenant: tenant} do
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
      %{db_conn: db_conn}
    end

    test "a private broadcast emits the write check and the payload size with the tenant region", %{
      tenant: tenant,
      db_conn: db_conn
    } do
      topic = random_string()
      sub = random_string()
      role = "authenticated"
      external_id = tenant.external_id
      payload_size = [:realtime, :tenants, :payload, :size]
      write_check = [:realtime, :tenants, :write_authorization_check]
      ref = :telemetry_test.attach_event_handlers(self(), [payload_size, write_check])

      create_rls_policies(db_conn, [:authenticated_write_broadcast], %{topic: topic})
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)

      auth_params = %{
        tenant_id: external_id,
        topic: topic,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      messages = %{messages: [%{topic: topic, payload: %{"data" => "private"}, event: "event1", private: true}]}

      assert :ok = broadcast(auth_params, tenant, messages, false)

      assert_receive {^write_check, ^ref, _, %{tenant: ^external_id, tenant_region: "us-east-1"}}

      assert_receive {^payload_size, ^ref, _,
                      %{tenant: ^external_id, tenant_region: "us-east-1", message_type: :broadcast}}
    end
  end

  describe "mixed public and private messages" do
    setup %{tenant: tenant} do
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
      %{db_conn: db_conn}
    end

    test "broadcasts both public and private messages together", %{tenant: tenant, db_conn: db_conn} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      create_rls_policies(db_conn, [:authenticated_write_broadcast], %{topic: topic})

      auth_params = %{
        tenant_id: tenant.external_id,
        topic: topic,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      broadcast_events_key = Tenants.events_per_second_key(tenant)

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn
        ^events_per_second_rate ->
          {:ok, %RateCounter{avg: 0}}

        _ ->
          {:ok,
           %RateCounter{
             avg: 0,
             limit: %{log: true, value: 10, measurement: :sum, triggered: false, log_fn: fn -> :ok end}
           }}
      end)

      expect(GenCounter, :add, 3, fn ^broadcast_events_key -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)

      Authorization
      |> expect(:build_authorization_params, fn params -> params end)
      |> expect(:get_write_authorizations, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      expect(TenantBroadcaster, :pubsub_broadcast, 3, fn _, _, _, _ -> :ok end)

      messages = %{
        messages: [
          %{topic: "public1", payload: %{"data" => "public"}, event: "event1", private: false},
          %{topic: topic, payload: %{"data" => "private"}, event: "event2", private: true},
          %{topic: "public2", payload: %{"data" => "public2"}, event: "event3"}
        ]
      }

      assert :ok = broadcast(auth_params, tenant, messages, false)

      broadcast_calls = calls(&TenantBroadcaster.pubsub_broadcast/4)
      assert length(broadcast_calls) == 3
    end
  end

  describe "Plug.Conn integration" do
    test "accepts and converts Plug.Conn to auth params", %{tenant: tenant} do
      topic = random_string()
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      messages = %{messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1"}]}

      expect(GenCounter, :add, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, 1, fn _, _, _, _ -> :ok end)

      conn =
        build_conn()
        |> Map.put(:assigns, %{
          claims: %{"sub" => "user123", "role" => "authenticated"},
          role: "authenticated",
          sub: "user123"
        })
        |> Map.put(:req_headers, [{"authorization", "Bearer token"}])

      assert :ok = broadcast(conn, tenant, messages, false)
    end
  end

  describe "message validation" do
    test "returns changeset error when topic is missing", %{tenant: tenant} do
      messages = %{messages: [%{payload: %{"data" => "test"}, event: "event1"}]}

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(nil, tenant, messages, false)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end

    test "returns changeset error when payload is missing", %{tenant: tenant} do
      topic = random_string()
      messages = %{messages: [%{topic: topic, event: "event1"}]}

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(nil, tenant, messages, false)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end

    test "returns changeset error when event is missing", %{tenant: tenant} do
      topic = random_string()
      messages = %{messages: [%{topic: topic, payload: %{"data" => "test"}}]}

      reject(&TenantBroadcaster.pubsub_broadcast/4)
      result = broadcast(nil, tenant, messages, false)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end

    test "returns changeset error when messages array is empty", %{tenant: tenant} do
      messages = %{messages: []}
      reject(&TenantBroadcaster.pubsub_broadcast/4)
      result = broadcast(nil, tenant, messages, false)
      assert {:error, %Ecto.Changeset{valid?: false}} = result
    end
  end

  describe "private-only tenant" do
    test "refuses the whole batch when one message is public, before it counts", %{tenant: tenant} do
      tenant = %{tenant | private_only: true}

      messages = %{
        messages: [
          %{topic: random_string(), payload: %{"data" => "test1"}, event: "event1", private: true},
          %{topic: random_string(), payload: %{"data" => "test2"}, event: "event2"}
        ]
      }

      reject(&Authorization.get_write_authorizations/3)
      reject(&GenCounter.add/1)
      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {{:error, :forbidden, "This project only allows private channels"},
              [{:rejected, :private_only}, {:rejected, :private_only}]} =
               BatchBroadcast.broadcast(nil, tenant, messages, false)
    end

    test "refuses public messages from a super user", %{tenant: tenant} do
      tenant = %{tenant | private_only: true}
      messages = %{messages: [%{topic: random_string(), payload: %{"data" => "test"}, event: "event1"}]}

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {:error, :forbidden, "This project only allows private channels"} =
               broadcast(nil, tenant, messages, true)
    end

    test "broadcasts private messages", %{tenant: tenant} do
      tenant = %{tenant | private_only: true}

      messages = %{
        messages: [%{topic: random_string(), payload: %{"data" => "test"}, event: "event1", private: true}]
      }

      expect(GenCounter, :add, fn _ -> :ok end)

      expect(TenantBroadcaster, :pubsub_broadcast, fn _, topic, _, _ ->
        assert String.contains?(topic, "-private")
        :ok
      end)

      assert {:ok, [:success]} = BatchBroadcast.broadcast(nil, tenant, messages, true)
    end
  end

  describe "rate limiting" do
    test "rejects broadcast when rate limit is exceeded", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      topic = random_string()
      messages = %{messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1"}]}

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate -> {:ok, %RateCounter{avg: tenant.max_events_per_second + 1}} end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(nil, tenant, messages, false)
      assert {:error, :too_many_requests, "You have exceeded your rate limit"} = result
    end

    test "rejects broadcast when batch would exceed rate limit", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)

      messages = %{
        messages:
          Enum.map(1..10, fn _ ->
            %{topic: random_string(), payload: %{"data" => "test"}, event: random_string()}
          end)
      }

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate ->
        {:ok, %RateCounter{avg: tenant.max_events_per_second - 5}}
      end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(nil, tenant, messages, false)

      assert {:error, :too_many_requests, "Too many messages to broadcast, please reduce the batch size"} = result
    end

    test "allows broadcast at rate limit boundary", %{tenant: tenant} do
      events_per_second_rate = Tenants.events_per_second_rate(tenant)
      broadcast_events_key = Tenants.events_per_second_key(tenant)
      current_rate = tenant.max_events_per_second - 2

      messages = %{
        messages: [
          %{topic: random_string(), payload: %{"data" => "test1"}, event: "event1"},
          %{topic: random_string(), payload: %{"data" => "test2"}, event: "event2"}
        ]
      }

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate ->
        {:ok, %RateCounter{avg: current_rate}}
      end)

      expect(GenCounter, :add, 2, fn ^broadcast_events_key -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, 2, fn _, _, _, _ -> :ok end)

      assert :ok = broadcast(nil, tenant, messages, false)
    end

    test "rejects broadcast when payload size exceeds tenant limit", %{tenant: tenant} do
      messages = %{
        messages: [
          %{
            topic: random_string(),
            payload: %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)},
            event: "event1"
          }
        ]
      }

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      result = broadcast(nil, tenant, messages, false)

      assert {:error,
              %Ecto.Changeset{
                valid?: false,
                changes: %{
                  messages: [%{errors: [payload: {"Payload size exceeds tenant limit", [validation: :payload_size]}]}]
                }
              }} = result
    end
  end

  describe "message persistence" do
    setup %{tenant: tenant} do
      {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
      Tenants.create_messages_partitions(db_conn)

      sub = random_string()
      role = "authenticated"

      auth_params = %{
        tenant_id: tenant.external_id,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      %{db_conn: db_conn, auth_params: auth_params}
    end

    test "the batch API never stores messages, even when authorized to persist", %{
      tenant: tenant,
      db_conn: db_conn,
      auth_params: auth_params
    } do
      topic = random_string()
      messages = %{messages: [%{topic: topic, payload: %{"data" => "x"}, event: "event1", private: true}]}

      expect(GenCounter, :add, fn _ -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, fn _, _, _, _ -> :ok end)
      expect(Connect, :lookup_or_start_connection, fn _ -> {:ok, db_conn} end)

      Authorization
      |> expect(:build_authorization_params, fn params -> params end)
      |> expect(:get_write_authorizations, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}}}
      end)

      assert :ok = broadcast(auth_params, tenant, messages, false)

      refute_eventually match?({:ok, [_ | _]}, Repo.all(db_conn, messages_for(topic), Message))
    end
  end

  describe "error handling" do
    test "returns error when tenant is nil" do
      messages = %{messages: [%{topic: "topic1", payload: %{"data" => "test"}, event: "event1"}]}
      assert {:error, :tenant_not_found} = broadcast(nil, nil, messages, false)
    end

    test "does not broadcast when tenant is suspended", %{tenant: tenant} do
      tenant = %{tenant | suspend: true}
      messages = %{messages: [%{topic: "topic1", payload: %{"data" => "test"}, event: "event1"}]}

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      assert {:error, :forbidden, "Tenant is suspended"} = broadcast(nil, tenant, messages, false)
      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end

    test "gracefully handles database connection errors for private messages", %{tenant: tenant} do
      topic = random_string()
      sub = random_string()
      role = "authenticated"

      auth_params = %{
        tenant_id: tenant.external_id,
        headers: [{"header-1", "value-1"}],
        claims: %{"sub" => sub, "role" => role, "exp" => Joken.current_time() + 1_000},
        role: role,
        sub: sub
      }

      events_per_second_rate = Tenants.events_per_second_rate(tenant)

      RateCounter
      |> stub(:new, fn _ -> {:ok, nil} end)
      |> stub(:get, fn ^events_per_second_rate -> {:ok, %RateCounter{avg: 0}} end)

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :connection_failed} end)

      reject(&TenantBroadcaster.pubsub_broadcast/4)

      messages = %{
        messages: [%{topic: topic, payload: %{"data" => "test"}, event: "event1", private: true}]
      }

      assert :ok = broadcast(auth_params, tenant, messages, false)

      assert calls(&TenantBroadcaster.pubsub_broadcast/4) == []
    end
  end

  describe "outcomes" do
    test "has one outcome for each message", %{tenant: tenant} do
      expect(GenCounter, :add, 2, fn _ -> :ok end)
      expect(TenantBroadcaster, :pubsub_broadcast, 2, fn _, _, _, _ -> :ok end)

      messages = %{
        messages: [
          %{topic: random_string(), payload: %{"data" => "test1"}, event: "event1"},
          %{topic: random_string(), payload: %{"data" => "test2"}, event: "event2"}
        ]
      }

      assert {:ok, [:success, :success]} = BatchBroadcast.broadcast(nil, tenant, messages, false)
    end

    test "every message of an invalid batch is unprocessable_entity, except an oversized one", %{tenant: tenant} do
      messages = %{
        messages: [
          %{topic: random_string(), payload: %{"data" => "test"}, event: "event1"},
          %{topic: random_string(), payload: %{"data" => "test"}},
          %{
            topic: random_string(),
            payload: %{"data" => random_string(tenant.max_payload_size_in_kb * 1000 + 1)},
            event: "e"
          }
        ]
      }

      assert {{:error, %Ecto.Changeset{}},
              [
                {:rejected, :unprocessable_entity},
                {:rejected, :unprocessable_entity},
                {:rejected, :payload_size_exceeded}
              ]} =
               BatchBroadcast.broadcast(nil, tenant, messages, false)
    end

    test "a list with entries that are not objects gives one unprocessable_entity per entry", %{tenant: tenant} do
      messages = %{
        messages: [
          %{topic: random_string(), payload: %{"data" => "test"}, event: "event1"},
          "oops",
          %{topic: random_string(), payload: %{"data" => "test"}, event: "event2"}
        ]
      }

      assert {{:error, %Ecto.Changeset{}}, outcomes} = BatchBroadcast.broadcast(nil, tenant, messages, false)
      assert outcomes == List.duplicate({:rejected, :unprocessable_entity}, 3)
    end

    test "a suspended tenant rejects every message", %{tenant: tenant} do
      messages = %{
        messages: [
          %{topic: "topic1", payload: %{"data" => "test"}, event: "event1"},
          %{topic: "topic2", payload: %{"data" => "test"}, event: "event2"}
        ]
      }

      assert {{:error, :forbidden, "Tenant is suspended"},
              [{:rejected, :realtime_disabled_for_tenant}, {:rejected, :realtime_disabled_for_tenant}]} =
               BatchBroadcast.broadcast(nil, %{tenant | suspend: true}, messages, false)
    end

    test "a missing tenant has no outcomes" do
      assert {{:error, :tenant_not_found}, []} = BatchBroadcast.broadcast(nil, nil, %{messages: []}, false)
    end
  end

  # BatchBroadcast.broadcast/4 returns {result, outcomes}. Most tests here are about the result, so they
  # go through this. The "outcomes" tests call BatchBroadcast directly.
  defp broadcast(auth_params, tenant, messages, super_user) do
    {result, _outcomes} = BatchBroadcast.broadcast(auth_params, tenant, messages, super_user)
    result
  end

  defp messages_for(topic), do: from(m in Message, where: m.topic == ^topic)
end
