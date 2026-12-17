defmodule RealtimeWeb.RealtimeChannel.RequestOutcomeTest do
  # The broadcast outcomes RealtimeChannel.handle_in/3 records.
  use Realtime.DataCase, async: true

  use Mimic

  setup :set_mimic_from_context

  import ExUnit.CaptureLog

  alias Ecto.UUID
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect
  alias RealtimeWeb.RealtimeChannel
  alias RealtimeWeb.RequestMetrics

  @payload %{"event" => "test", "payload" => %{"a" => "b"}}

  @event RequestMetrics.event()

  setup do
    telemetry_ref = :telemetry_test.attach_event_handlers(self(), [@event])
    {:ok, telemetry_ref: telemetry_ref}
  end

  setup context do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    RateCounter.new(Tenants.events_per_second_rate(tenant), tick: 100)

    {:ok, db_conn} = Connect.lookup_or_start_connection(tenant.external_id)
    assert Connect.ready?(tenant.external_id)

    Map.merge(context, %{tenant: tenant, tenant_id: tenant.external_id, db_conn: db_conn, topic: random_string()})
  end

  describe "private broadcast" do
    test "a permitted broadcast is a success", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true}})

      assert {:reply, :ok, _} = RealtimeChannel.handle_in("broadcast", @payload, socket)

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, request: :broadcast, transport: :ws, outcome: :success, reason: :none}}

      refute_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}
    end

    test "the client still gets the same reply", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket = socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: false}})

      assert {:reply, {:error, %{error: :unauthorized}}, returned} =
               RealtimeChannel.handle_in("broadcast", @payload, socket)

      assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: :rejected}}
      assert returned.assigns == socket.assigns
    end

    test "a policy deny is rejected, with or without ack", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      for ack <- [true, false] do
        socket =
          socket_fixture(tenant, topic,
            ack_broadcast: ack,
            policies: %Policies{broadcast: %BroadcastPolicies{write: false}}
          )

        RealtimeChannel.handle_in("broadcast", @payload, socket)

        assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: :rejected, reason: :unauthorized}}
      end
    end

    test "an oversized payload is rejected, with or without ack", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      payload = oversized_payload(tenant)

      for ack <- [true, false] do
        socket =
          socket_fixture(tenant, topic,
            ack_broadcast: ack,
            policies: %Policies{broadcast: %BroadcastPolicies{write: true}}
          )

        RealtimeChannel.handle_in("broadcast", payload, socket)

        assert_receive {@event, ^telemetry_ref, _,
                        %{tenant: ^tenant_id, outcome: :rejected, reason: :payload_size_exceeded}}
      end
    end

    test "unacked broadcasts are classified even though the reply is a bare noreply", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> {:error, :query_canceled, "timeout"} end)
      socket = socket_fixture(tenant, topic, ack_broadcast: false, policies: nil)

      assert {:noreply, _} = RealtimeChannel.handle_in("broadcast", @payload, socket)

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, outcome: :upstream_failure, reason: :query_canceled}}
    end

    test "authorization errors are classified by cause", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      cases = [
        {{:error, :rls_policy_error, "raised"}, :upstream_failure, :rls_policy_error},
        {{:error, :query_canceled, "timeout"}, :upstream_failure, :query_canceled},
        {{:error, :missing_partition}, :internal_failure, :missing_partition},
        {{:error, :tenant_database_unavailable}, :upstream_failure, :unable_to_connect_to_project},
        {{:error, :increase_connection_pool}, :upstream_failure, :increase_connection_pool},
        {{:error, :something_unexpected}, :internal_failure, :unable_to_set_policies}
      ]

      for {error, outcome, reason} <- cases do
        expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> error end)
        socket = socket_fixture(tenant, topic, policies: nil)

        assert {:reply, {:error, %{error: ^reason}}, _} = RealtimeChannel.handle_in("broadcast", @payload, socket)

        assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: ^outcome, reason: ^reason}},
                       500,
                       "for #{inspect(error)}"
      end
    end

    test "tenant database connection errors are upstream failures", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      # {error, outcome, the ack, the recorded reason}. The recorded reason is the error code, underscored.
      cases = [
        {{:error, :tenant_db_too_many_connections}, :upstream_failure, :database_lack_of_connections,
         :database_lack_of_connections},
        {{:error, :connect_rate_limit_reached}, :upstream_failure, :database_connection_rate_limit_reached,
         :database_connection_rate_limit_reached},
        {{:error, :initializing}, :upstream_failure, :initializing_project_connection,
         :initializing_project_connection},
        {{:error, :rpc_error, :timeout}, :internal_failure, :unable_to_handle_broadcast, :timeout_on_rpc_call},
        {{:error, :rpc_error, "badrpc"}, :internal_failure, :unable_to_handle_broadcast, :error_on_rpc_call},
        {{:error, :tenant_suspended}, :rejected, :realtime_disabled_for_tenant, :realtime_disabled_for_tenant},
        # The catalog lists it for other paths, and a broadcast does not
        {{:error, :tenant_not_found}, :internal_failure, :unable_to_handle_broadcast, :tenant_not_found}
      ]

      for {error, outcome, ack, reason} <- cases do
        expect(Connect, :lookup_or_start_connection, fn _ -> error end)
        socket = socket_fixture(tenant, topic)

        assert {:reply, {:error, %{error: ^ack}}, _} = RealtimeChannel.handle_in("broadcast", @payload, socket)

        assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: ^outcome, reason: ^reason}},
                       500,
                       "for #{inspect(error)}"
      end
    end

    test "a crash is counted as an internal failure and still raised", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> raise "boom" end)
      socket = socket_fixture(tenant, topic, policies: nil)

      assert_raise RuntimeError, "boom", fn -> RealtimeChannel.handle_in("broadcast", @payload, socket) end

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, request: :broadcast, outcome: :internal_failure, reason: :error}}

      refute_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}
    end
  end

  describe "public broadcast" do
    test "is a success", %{telemetry_ref: telemetry_ref, tenant: tenant, tenant_id: tenant_id, topic: topic} do
      socket = socket_fixture(tenant, topic, private?: false)

      assert {:reply, :ok, _} = RealtimeChannel.handle_in("broadcast", @payload, socket)

      assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: :success, reason: :none}}
    end

    test "an oversized payload is rejected", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket = socket_fixture(tenant, topic, private?: false)

      RealtimeChannel.handle_in("broadcast", oversized_payload(tenant), socket)

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, outcome: :rejected, reason: :payload_size_exceeded}}
    end
  end

  describe "persisted broadcast with ack" do
    @persist_payload {"test", :json, ~s({"a":"b"}), %{"persist" => %{}}}

    test "is recorded when the persisted result is replied to", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket =
        socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}})

      assert {:noreply, socket} = RealtimeChannel.handle_in("broadcast", @persist_payload, socket)
      refute_received {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}

      assert_receive {{:persisted, _ref}, {:ok, id}} = message, 1_000
      assert {:noreply, _socket} = RealtimeChannel.handle_info(message, socket)

      assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: :ok, payload: %{id: ^id}}}
      assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: :success, reason: :none}}
    end

    test "with no result within the ack timeout is recorded as persistence_timeout", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket =
        socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}})

      assert {:noreply, socket} = RealtimeChannel.handle_in("broadcast", @persist_payload, socket)
      assert [{ref, {_socket_ref, timer}}] = Map.to_list(socket.assigns.pending_acks)
      assert Process.read_timer(timer) > 0

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:persist_timeout, ref}, socket)

      assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: :error, payload: %{error: :persistence_timeout}}}

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, outcome: :upstream_failure, reason: :persistence_timeout}}
    end

    for {code, outcome} <- [
          persistence_failed: :upstream_failure,
          persistence_unavailable: :upstream_failure,
          persistence_buffer_full: :rejected
        ] do
      test "a late #{code} result replies #{code} and is recorded as #{outcome}", %{
        telemetry_ref: telemetry_ref,
        tenant: tenant,
        tenant_id: tenant_id,
        topic: topic
      } do
        # No real result arrives to race the one that this test sends
        stub(Realtime.Messages, :persist, fn _conn, _tenant_id, _topic, _event, _payload, _opts -> :ok end)

        socket =
          socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}})

        assert {:noreply, socket} = RealtimeChannel.handle_in("broadcast", @persist_payload, socket)
        assert [{ref, _}] = Map.to_list(socket.assigns.pending_acks)

        assert {:noreply, _socket} =
                 RealtimeChannel.handle_info({{:persisted, ref}, {:error, unquote(code)}}, socket)

        assert_receive {:ack_reply, %Phoenix.Socket.Reply{status: :error, payload: %{error: unquote(code)}}}

        assert_receive {@event, ^telemetry_ref, _,
                        %{tenant: ^tenant_id, outcome: unquote(outcome), reason: unquote(code)}}
      end
    end

    @invalid_ttl_payload {"test", :json, ~s({"a":"b"}), %{"persist" => %{"ttl" => 0}}}

    # {code, payload, persist policy, empty persist bucket}
    for {code, payload, persist_policy, over_cap} <- [
          {:persistence_rate_limit, @persist_payload, true, true},
          {:persistence_unauthorized, @persist_payload, false, false},
          {:persistence_invalid_ttl, @invalid_ttl_payload, true, false}
        ] do
      test "a refused persistence replies #{code} and is recorded as rejected", %{
        telemetry_ref: telemetry_ref,
        tenant: tenant,
        tenant_id: tenant_id,
        topic: topic
      } do
        policies = %Policies{broadcast: %BroadcastPolicies{write: true, persist: unquote(persist_policy)}}
        bucket_opts = if unquote(over_cap), do: [persist_bucket: over_cap_bucket()], else: []
        socket = socket_fixture(tenant, topic, [policies: policies] ++ bucket_opts)

        assert {:reply, {:error, %{error: unquote(code)}}, _} =
                 RealtimeChannel.handle_in("broadcast", unquote(Macro.escape(payload)), socket)

        assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id, outcome: :rejected, reason: unquote(code)}}
      end
    end

    test "a payload that cannot be persisted replies persistence_failed and is recorded as unable_to_persist_message",
         %{telemetry_ref: telemetry_ref, tenant: tenant, tenant_id: tenant_id, topic: topic} do
      socket =
        socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}})

      payload = {"test", :text, "a text payload", %{"persist" => %{}}}

      capture_log(fn ->
        assert {:reply, {:error, %{error: :persistence_failed}}, _} =
                 RealtimeChannel.handle_in("broadcast", payload, socket)
      end)

      assert_receive {@event, ^telemetry_ref, _,
                      %{tenant: ^tenant_id, outcome: :upstream_failure, reason: :unable_to_persist_message}}
    end

    test "ignores a result that comes after the ack timeout", %{
      telemetry_ref: telemetry_ref,
      tenant: tenant,
      tenant_id: tenant_id,
      topic: topic
    } do
      socket =
        socket_fixture(tenant, topic, policies: %Policies{broadcast: %BroadcastPolicies{write: true, persist: true}})

      assert {:noreply, socket} = RealtimeChannel.handle_in("broadcast", @persist_payload, socket)
      [ref] = Map.keys(socket.assigns.pending_acks)

      # The timeout is handled before the persisted result, as when the write takes longer than the ack timeout.
      assert {:noreply, socket} = RealtimeChannel.handle_info({:persist_timeout, ref}, socket)
      assert_receive {:ack_reply, _}
      assert_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}

      assert_receive {{:persisted, ^ref}, {:ok, _id}} = message, 1_000
      assert {:noreply, socket} = RealtimeChannel.handle_info(message, socket)
      assert socket.assigns.pending_acks == %{}
      refute_receive {:ack_reply, _}
      refute_received {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}
    end
  end

  test "requests other than broadcast are not tracked yet", %{
    telemetry_ref: telemetry_ref,
    tenant: tenant,
    tenant_id: tenant_id,
    topic: topic
  } do
    socket = socket_fixture(tenant, topic)

    assert {:noreply, _} = RealtimeChannel.handle_in("unknown_type", %{}, socket)

    refute_receive {@event, ^telemetry_ref, _, %{tenant: ^tenant_id}}
  end

  defmodule AckSerializer do
    def encode!(reply), do: {:ack_reply, reply}
  end

  defp over_cap_bucket do
    bucket = Realtime.TokenBucket.per_second(1, 1)
    :ok = Realtime.TokenBucket.take(bucket)
    bucket
  end

  defp oversized_payload(tenant) do
    %{"event" => "test", "payload" => %{"data" => String.duplicate("a", (tenant.max_payload_size_in_kb + 1) * 1000)}}
  end

  defp socket_fixture(tenant, topic, opts \\ []) do
    policies = Keyword.get(opts, :policies, %Policies{broadcast: %BroadcastPolicies{write: nil, read: true}})
    ack_broadcast = Keyword.get(opts, :ack_broadcast, true)
    private? = Keyword.get(opts, :private?, true)

    claims = %{sub: UUID.generate(), role: "authenticated", exp: Joken.current_time() + 1_000}
    jwt = Joken.generate_and_sign!(%{}, claims, Joken.Signer.create("HS256", "secret"))

    authorization_context =
      Authorization.build_authorization_params(%{
        tenant_id: tenant.external_id,
        topic: topic,
        jwt: jwt,
        claims: claims,
        headers: [{"header-1", "value-1"}],
        role: claims.role,
        sub: claims.sub
      })

    %Phoenix.Socket{
      joined: true,
      ref: "1",
      join_ref: "1",
      topic: "realtime:#{topic}",
      transport_pid: self(),
      serializer: AckSerializer,
      assigns: %{
        tenant_topic: "realtime:#{topic}",
        ack_broadcast: ack_broadcast,
        self_broadcast: true,
        policies: policies,
        authorization_context: authorization_context,
        private?: private?,
        tenant: tenant.external_id,
        # `RealtimeWeb.UserSocket.connect/3` gives every socket this
        log_level: :error
      },
      # `RealtimeWeb.UserSocket.connect/3` gives every socket these
      private: %{
        broadcast_bucket: Realtime.TokenBucket.per_second(1_000, 100),
        persist_bucket: Keyword.get(opts, :persist_bucket, Realtime.TokenBucket.per_second(500, 50))
      }
    }
  end
end
