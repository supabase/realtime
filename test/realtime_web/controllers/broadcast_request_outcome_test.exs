defmodule RealtimeWeb.BroadcastRequestOutcomeTest do
  # The reply, the log lines and the outcomes of each HTTP broadcast error. The single endpoint records one
  # outcome per request. The batch endpoint records one per message, because it answers 202 even when it
  # drops messages.
  use RealtimeWeb.ConnCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  setup :set_mimic_from_context

  alias Realtime.Messages
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Connect
  alias RealtimeWeb.RequestMetrics

  @event RequestMetrics.event()

  setup_all do
    tenant = TestTenantDb.checkout_tenant_unboxed(run_migrations: true)
    %{tenant: tenant}
  end

  # :telemetry_test handlers see events from every process, so outcomes/2 keeps only this tenant's.
  setup %{conn: conn, tenant: tenant} do
    ref = :telemetry_test.attach_event_handlers(self(), [@event])
    Realtime.Tenants.Cache.update_cache(tenant)
    # Drop deliveries counted by previous tests sharing this tenant
    Realtime.GenCounter.reset(Tenants.events_per_second_key(tenant))

    {:ok, conn: generate_conn(conn, tenant), ref: ref}
  end

  defp generate_conn(conn, tenant) do
    now = System.system_time(:second)
    claims = %{role: "test", iat: now, exp: now + 100_000}

    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{generate_jwt_token(tenant, claims)}")
    |> then(&%{&1 | host: "#{tenant.external_id}.supabase.com"})
  end

  # The request has already returned, so every event it recorded is in the mailbox.
  defp outcomes(ref, tenant, acc \\ []) do
    tenant_id = tenant.external_id

    receive do
      {@event, ^ref, _measurements, %{tenant: ^tenant_id} = metadata} -> outcomes(ref, tenant, [metadata | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp single(conn, query \\ "", body \\ %{"data" => "test"}) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(Routes.broadcast_single_path(conn, :broadcast, "room:123", "message") <> query, body)
  end

  defp batch(conn, messages), do: post(conn, Routes.broadcast_path(conn, :broadcast), %{"messages" => messages})

  defp message(attrs \\ %{}), do: Map.merge(%{"topic" => "room:123", "event" => "e", "payload" => %{"a" => 1}}, attrs)

  defp private_message(attrs \\ %{}), do: message(Map.put(attrs, "private", true))

  defp oversized(tenant), do: %{"data" => String.duplicate("a", tenant.max_payload_size_in_kb * 1024)}

  # The single endpoint asks for a list of extensions, the batch endpoint for one.
  defp permit_writes(write?) do
    expect(Authorization, :get_write_authorizations, fn _, _, extensions
                                                        when extensions in [:broadcast, [:broadcast]] ->
      {:ok, %Policies{broadcast: %BroadcastPolicies{write: write?}}}
    end)
  end

  # RateCounter.get runs twice per request: once in the request rate limiter plug, then once for the
  # events rate. Only the events rate call runs `on_events_rate`; the plug's call reads zero.
  defp expect_events_rate(tenant, on_events_rate) do
    events_per_second_rate = Tenants.events_per_second_rate(tenant)

    expect(RateCounter, :get, 2, fn
      ^events_per_second_rate -> on_events_rate.()
      _ -> {:ok, %RateCounter{avg: 0}}
    end)
  end

  # The request counter plug also calls GenCounter.add/1, so only the events counter key fails the test.
  defp refute_events_counted(tenant) do
    events_key = Tenants.events_per_second_key(tenant)

    stub(Realtime.GenCounter, :add, fn
      ^events_key -> flunk("the message counted as an event")
      _key -> :ok
    end)
  end

  defp dependency_returns(:authorization, result),
    do:
      expect(Authorization, :get_write_authorizations, fn _, _, extensions
                                                          when extensions in [:broadcast, [:broadcast]] ->
        result
      end)

  defp dependency_returns(:connect, result), do: expect(Connect, :lookup_or_start_connection, fn _ -> result end)

  # Runs `fun` and returns its result with the error log lines that this tenant's request wrote, as
  # "[level] Code: text". capture_log sees every process, so a line counts only when it has:
  #   * `request_id` metadata, which only the request process has. The tenant's Connect process does not.
  #   * this tenant's `project` metadata.
  #   * `error_code` metadata, which Phoenix's request lines do not have.
  defp with_log_lines(tenant, fun) do
    {result, log} =
      with_log(
        [
          level: :warning,
          colors: [enabled: false],
          format: "$metadata\u001F[$level] $message\u001E",
          metadata: [:request_id, :error_code, :project]
        ],
        fun
      )

    project = "project=#{tenant.external_id} "

    lines =
      for record <- String.split(log, "\u001E", trim: true),
          [metadata, line] = String.split(record, "\u001F", parts: 2),
          metadata =~ "request_id=" and metadata =~ "error_code=" and metadata =~ project,
          do: line

    {result, lines}
  end

  # The log line that FallbackController writes for a changeset
  defp changeset_line(errors), do: "[error] UnprocessableEntity: " <> inspect(errors, pretty: true)

  describe "single broadcast" do
    test "a public broadcast is a success", %{conn: conn, ref: ref, tenant: tenant} do
      assert single(conn).status == 202

      assert [%{request: :broadcast, transport: :http, outcome: :success, reason: :none}] = outcomes(ref, tenant)
    end

    test "a permitted private broadcast is a success", %{conn: conn, ref: ref, tenant: tenant} do
      permit_writes(true)

      assert single(conn, "?private=true").status == 202

      assert [%{request: :broadcast, transport: :http, outcome: :success, reason: :none}] = outcomes(ref, tenant)
    end

    test "a suspended tenant is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | suspend: true})

      {conn, lines} = with_log_lines(tenant, fn -> single(conn) end)

      assert json_response(conn, 403) == %{"message" => "Tenant is suspended"}
      assert lines == []
      assert [%{transport: :http, outcome: :rejected, reason: :realtime_disabled_for_tenant}] = outcomes(ref, tenant)
    end

    test "a private-only tenant refuses a public broadcast", %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | private_only: true})
      refute_events_counted(tenant)

      {conn, lines} = with_log_lines(tenant, fn -> single(conn) end)

      assert json_response(conn, 403) == %{"message" => "This project only allows private channels"}
      assert lines == []
      assert [%{transport: :http, outcome: :rejected, reason: :private_only}] = outcomes(ref, tenant)
    end

    test "a private-only tenant accepts a permitted private broadcast", %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | private_only: true})
      permit_writes(true)

      assert single(conn, "?private=true").status == 202

      assert [%{transport: :http, outcome: :success, reason: :none}] = outcomes(ref, tenant)
    end

    test "an oversized payload is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      {conn, lines} = with_log_lines(tenant, fn -> single(conn, "", oversized(tenant)) end)

      assert json_response(conn, 422) == %{"errors" => %{"payload" => ["Payload size exceeds tenant limit"]}}
      assert lines == [changeset_line(%{payload: ["Payload size exceeds tenant limit"]})]
      assert [%{transport: :http, outcome: :rejected, reason: :payload_size_exceeded}] = outcomes(ref, tenant)
    end

    test "a JSON body that is not an object is a success", %{conn: conn, ref: ref, tenant: tenant} do
      assert single(conn, "", "[1,2,3]").status == 202

      assert [%{request: :broadcast, transport: :http, outcome: :success, reason: :none}] = outcomes(ref, tenant)
    end

    # The controller rejects a persist ttl that is not valid, before SingleBroadcast is called.
    test "an invalid persist ttl is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      message = "persist ttl must be a positive integer of seconds from 1 to #{Messages.max_ttl_seconds()}"

      {conn, lines} = with_log_lines(tenant, fn -> single(conn, "?private=true&persist[ttl]=0") end)

      assert json_response(conn, 422) == %{"message" => message}
      assert lines == ["[error] UnprocessableEntity: " <> message]
      assert [%{transport: :http, outcome: :rejected, reason: :persistence_invalid_ttl}] = outcomes(ref, tenant)
    end

    test "persist without private is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      {conn, lines} = with_log_lines(tenant, fn -> single(conn, "?persist=true") end)

      assert json_response(conn, 422) == %{"errors" => %{"persist" => ["can only be used on private channels"]}}
      assert lines == [changeset_line(%{persist: ["can only be used on private channels"]})]
      assert [%{transport: :http, outcome: :rejected, reason: :unprocessable_entity}] = outcomes(ref, tenant)
    end

    # Two errors here, a payload size error and a persist error. The size error names the cause.
    test "a request with several validation errors is counted once", %{conn: conn, ref: ref, tenant: tenant} do
      {conn, lines} = with_log_lines(tenant, fn -> single(conn, "?persist=true", oversized(tenant)) end)

      errors = %{payload: ["Payload size exceeds tenant limit"], persist: ["can only be used on private channels"]}

      assert json_response(conn, 422) == %{
               "errors" => %{
                 "payload" => ["Payload size exceeds tenant limit"],
                 "persist" => ["can only be used on private channels"]
               }
             }

      assert lines == [changeset_line(errors)]
      assert [%{transport: :http, outcome: :rejected, reason: :payload_size_exceeded}] = outcomes(ref, tenant)
    end

    test "exceeding the rate limit is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      expect_events_rate(tenant, fn -> {:ok, %RateCounter{avg: tenant.max_events_per_second + 1}} end)

      {conn, lines} = with_log_lines(tenant, fn -> single(conn) end)

      assert json_response(conn, 429) == %{"message" => "You have exceeded your rate limit"}
      assert lines == []

      assert [%{transport: :http, outcome: :rejected, reason: :message_per_second_rate_limit_reached}] =
               outcomes(ref, tenant)
    end

    test "a denied private broadcast is rejected", %{conn: conn, ref: ref, tenant: tenant} do
      permit_writes(false)

      {conn, lines} = with_log_lines(tenant, fn -> single(conn, "?private=true") end)

      assert json_response(conn, 403) == %{"message" => "Unauthorized"}
      assert lines == []
      assert [%{transport: :http, outcome: :rejected, reason: :unauthorized}] = outcomes(ref, tenant)
    end

    # The status the client sees stays as it is today. The outcome does not come from the status.
    # A 422 writes a second line, from FallbackController.
    for row <- [
          %{
            name: "rls policy error",
            mock: {:authorization, {:error, :rls_policy_error, "x"}},
            status: 422,
            message: "RLS policy error",
            lines: ["[error] RlsPolicyError: x", "[error] UnprocessableEntity: RLS policy error"],
            outcome: :upstream_failure,
            reason: :rls_policy_error
          },
          %{
            name: "query canceled",
            mock: {:authorization, {:error, :query_canceled, "x"}},
            status: 422,
            message: "Query canceled",
            lines: ["[error] QueryCanceled: x", "[error] UnprocessableEntity: Query canceled"],
            outcome: :upstream_failure,
            reason: :query_canceled
          },
          %{
            name: "connection pool exhausted",
            mock: {:authorization, {:error, :increase_connection_pool}},
            status: 429,
            message: "Connection pool exhausted",
            lines: [],
            outcome: :upstream_failure,
            reason: :increase_connection_pool
          },
          %{
            name: "tenant database unavailable",
            mock: {:connect, {:error, :tenant_database_unavailable}},
            status: 422,
            message: "Tenant database unavailable",
            lines: [
              "[error] UnableToConnectToProject: Realtime was unable to connect to the project database",
              "[error] UnprocessableEntity: Tenant database unavailable"
            ],
            outcome: :upstream_failure,
            reason: :unable_to_connect_to_project
          },
          %{
            name: "tenant database initializing",
            mock: {:connect, {:error, :initializing}},
            status: 422,
            message: "Tenant database initializing",
            lines: ["[error] UnprocessableEntity: Tenant database initializing"],
            outcome: :upstream_failure,
            reason: :initializing_project_connection
          },
          %{
            name: "tenant database connection initializing",
            mock: {:connect, {:error, :tenant_database_connection_initializing}},
            status: 422,
            message: "Tenant database initializing",
            lines: ["[error] UnprocessableEntity: Tenant database initializing"],
            outcome: :upstream_failure,
            reason: :initializing_project_connection
          },
          %{
            name: "tenant database has too many connections",
            mock: {:connect, {:error, :tenant_db_too_many_connections}},
            status: 422,
            message: "Tenant database has too many connections",
            lines: [
              "[error] DatabaseLackOfConnections: Database can't accept more connections, Realtime won't connect",
              "[error] UnprocessableEntity: Tenant database has too many connections"
            ],
            outcome: :upstream_failure,
            reason: :database_lack_of_connections
          },
          %{
            name: "connect rate limit reached",
            mock: {:connect, {:error, :connect_rate_limit_reached}},
            status: 422,
            message: "Connect rate limit reached",
            lines: ["[error] UnprocessableEntity: Connect rate limit reached"],
            outcome: :upstream_failure,
            reason: :database_connection_rate_limit_reached
          },
          %{
            name: "missing messages partition",
            mock: {:authorization, {:error, :missing_partition}},
            status: 422,
            message: "Missing messages partition",
            lines: [
              "[error] MissingPartition: Realtime was unable to find the expected messages partition",
              "[error] UnprocessableEntity: Missing messages partition"
            ],
            outcome: :internal_failure,
            reason: :missing_partition
          },
          %{
            name: "rpc timeout",
            mock: {:connect, {:error, :rpc_error, :timeout}},
            status: 500,
            message: "RPC error",
            lines: ["[error] TimeoutOnRpcCall: Node request timeout"],
            outcome: :internal_failure,
            reason: :timeout_on_rpc_call
          },
          %{
            name: "rpc error",
            mock: {:connect, {:error, :rpc_error, :badrpc}},
            status: 500,
            message: "RPC error",
            lines: ["[error] ErrorOnRpcCall: RPC call error: :badrpc"],
            outcome: :internal_failure,
            reason: :error_on_rpc_call
          },
          %{
            name: "unexpected authorization error",
            mock: {:authorization, {:error, "boom"}},
            status: 500,
            message: "Unable to authorize broadcast",
            lines: ["[error] UnableToSetPolicies: boom"],
            outcome: :internal_failure,
            reason: :unable_to_set_policies
          }
        ] do
      test "#{row.name} is #{row.outcome} (#{row.reason}) and the client sees #{row.status}", %{
        conn: conn,
        ref: ref,
        tenant: tenant
      } do
        row = unquote(Macro.escape(row))
        {dependency, result} = row.mock
        dependency_returns(dependency, result)

        {conn, lines} = with_log_lines(tenant, fn -> single(conn, "?private=true") end)

        assert json_response(conn, row.status) == %{"message" => row.message}
        assert lines == row.lines
        assert [%{transport: :http, outcome: outcome, reason: reason}] = outcomes(ref, tenant)
        assert {outcome, reason} == {row.outcome, row.reason}
      end
    end

    test "a crash is an internal failure", %{conn: conn, ref: ref, tenant: tenant} do
      expect_events_rate(tenant, fn -> raise "boom" end)

      assert_raise_any(fn -> single(conn) end)

      assert [%{request: :broadcast, transport: :http, outcome: :internal_failure, reason: :error}] =
               outcomes(ref, tenant)
    end

    test "exactly one outcome per request", %{conn: conn, ref: ref, tenant: tenant} do
      single(conn)
      single(conn)

      assert [%{outcome: :success}, %{outcome: :success}] = outcomes(ref, tenant)
    end
  end

  describe "batch broadcast" do
    test "every message of an accepted batch is a success", %{conn: conn, ref: ref, tenant: tenant} do
      assert batch(conn, [message(), message(), message()]).status == 202

      assert [
               %{request: :broadcast, transport: :http, outcome: :success, reason: :none},
               %{outcome: :success},
               %{outcome: :success}
             ] = outcomes(ref, tenant)
    end

    test "permitted private messages are a success", %{conn: conn, ref: ref, tenant: tenant} do
      permit_writes(true)

      assert batch(conn, [private_message(), private_message()]).status == 202

      assert [%{outcome: :success}, %{outcome: :success}] = outcomes(ref, tenant)
    end

    test "denied private messages are rejected per message even though the batch answers 202", %{
      conn: conn,
      ref: ref,
      tenant: tenant
    } do
      permit_writes(false)

      {conn, lines} =
        with_log_lines(tenant, fn -> batch(conn, [private_message(), private_message(), private_message()]) end)

      assert conn.status == 202
      assert lines == []

      assert [
               %{transport: :http, outcome: :rejected, reason: :unauthorized},
               %{outcome: :rejected, reason: :unauthorized},
               %{outcome: :rejected, reason: :unauthorized}
             ] = outcomes(ref, tenant)
    end

    test "messages dropped by an upstream failure are upstream failures per message, with a 202", %{
      conn: conn,
      ref: ref,
      tenant: tenant
    } do
      dependency_returns(:connect, {:error, :tenant_database_unavailable})

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [private_message(), private_message()]) end)

      assert conn.status == 202
      assert lines == []

      assert [
               %{transport: :http, outcome: :upstream_failure, reason: :unable_to_connect_to_project},
               %{outcome: :upstream_failure, reason: :unable_to_connect_to_project}
             ] = outcomes(ref, tenant)
    end

    # The messages are dropped and the batch still answers 202, so only the outcome shows the cause.
    # The batch writes no log line for them.
    for {name, mock, outcome, reason} <- [
          {"tenant database initializing", {:connect, {:error, :initializing}}, :upstream_failure,
           :initializing_project_connection},
          {"tenant database connection initializing", {:connect, {:error, :tenant_database_connection_initializing}},
           :upstream_failure, :initializing_project_connection},
          {"tenant database has too many connections", {:connect, {:error, :tenant_db_too_many_connections}},
           :upstream_failure, :database_lack_of_connections},
          {"connect rate limit reached", {:connect, {:error, :connect_rate_limit_reached}}, :upstream_failure,
           :database_connection_rate_limit_reached},
          {"rpc timeout", {:connect, {:error, :rpc_error, :timeout}}, :internal_failure, :timeout_on_rpc_call},
          {"rpc error", {:connect, {:error, :rpc_error, :badrpc}}, :internal_failure, :error_on_rpc_call},
          {"rls policy error", {:authorization, {:error, :rls_policy_error, "x"}}, :upstream_failure,
           :rls_policy_error},
          {"query canceled", {:authorization, {:error, :query_canceled, "x"}}, :upstream_failure, :query_canceled},
          {"connection pool exhausted", {:authorization, {:error, :increase_connection_pool}}, :upstream_failure,
           :increase_connection_pool},
          {"missing messages partition", {:authorization, {:error, :missing_partition}}, :internal_failure,
           :missing_partition},
          {"unexpected authorization error", {:authorization, {:error, "boom"}}, :internal_failure,
           :unable_to_set_policies}
        ] do
      test "#{name} drops the messages as #{outcome} (#{reason}), with a 202", %{conn: conn, ref: ref, tenant: tenant} do
        {dependency, result} = unquote(Macro.escape(mock))
        dependency_returns(dependency, result)

        {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [private_message(), private_message()]) end)

        assert conn.status == 202
        assert lines == []

        assert [
                 %{transport: :http, outcome: unquote(outcome), reason: unquote(reason)},
                 %{outcome: unquote(outcome), reason: unquote(reason)}
               ] = outcomes(ref, tenant)
      end
    end

    test "topics in one batch are classified separately", %{conn: conn, ref: ref, tenant: tenant} do
      expect(Authorization, :get_write_authorizations, 2, fn _, %{topic: topic}, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: topic == "room:allowed"}}}
      end)

      messages = [
        private_message(%{"topic" => "room:denied"}),
        private_message(%{"topic" => "room:allowed"}),
        private_message(%{"topic" => "room:denied"})
      ]

      assert batch(conn, messages).status == 202

      outcomes = outcomes(ref, tenant)

      assert [:rejected, :rejected, :success] = outcomes |> Enum.map(& &1.outcome) |> Enum.sort()
      assert [:unauthorized, :unauthorized] = for(%{outcome: :rejected, reason: reason} <- outcomes, do: reason)
    end

    test "a mixed batch is counted message by message", %{conn: conn, ref: ref, tenant: tenant} do
      permit_writes(false)

      assert batch(conn, [message(), private_message(), message()]).status == 202

      assert [:rejected, :success, :success] = outcomes(ref, tenant) |> Enum.map(& &1.outcome) |> Enum.sort()
    end

    # Messages to the same topic share one authorization check, but each one is counted.
    test "messages to the same private topic are each counted", %{conn: conn, ref: ref, tenant: tenant} do
      expect(Authorization, :get_write_authorizations, 1, fn _, _, :broadcast ->
        {:ok, %Policies{broadcast: %BroadcastPolicies{write: true}}}
      end)

      batch(conn, [private_message(), private_message()])

      assert [%{outcome: :success}, %{outcome: :success}] = outcomes(ref, tenant)
    end

    # A valid message is only dropped with its batch, so it gets :unprocessable_entity.
    test "each message of a rejected batch gets its own reason", %{conn: conn, ref: ref, tenant: tenant} do
      messages = [
        message(),
        %{"topic" => "room:123"},
        message(),
        message(%{"payload" => oversized(tenant)})
      ]

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, messages) end)

      assert json_response(conn, 422) == %{
               "errors" => %{
                 "messages" => [
                   %{},
                   %{"event" => ["can't be blank"], "payload" => ["can't be blank"]},
                   %{},
                   %{"payload" => ["Payload size exceeds tenant limit"]}
                 ]
               }
             }

      assert lines == [
               changeset_line(%{
                 messages: [
                   %{},
                   %{event: ["can't be blank"], payload: ["can't be blank"]},
                   %{},
                   %{payload: ["Payload size exceeds tenant limit"]}
                 ]
               })
             ]

      assert [
               %{transport: :http, outcome: :rejected, reason: :unprocessable_entity},
               %{outcome: :rejected, reason: :unprocessable_entity},
               %{outcome: :rejected, reason: :unprocessable_entity},
               %{outcome: :rejected, reason: :payload_size_exceeded}
             ] = outcomes(ref, tenant)
    end

    test "a message with a size error and another error is counted as oversized", %{
      conn: conn,
      ref: ref,
      tenant: tenant
    } do
      invalid_and_oversized = %{"topic" => "room:123", "payload" => oversized(tenant)}

      assert batch(conn, [invalid_and_oversized]).status == 422

      assert [%{outcome: :rejected, reason: :payload_size_exceeded}] = outcomes(ref, tenant)
    end

    # Without a list there are no messages to build changesets for, so the request is one rejection.
    test "input that is not a list of messages is counted once as invalid", %{conn: conn, ref: ref, tenant: tenant} do
      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, "not a list") end)

      assert json_response(conn, 422) == %{"errors" => %{"messages" => ["is invalid"]}}
      assert lines == [changeset_line(%{messages: ["is invalid"]})]

      assert [%{transport: :http, outcome: :rejected, reason: :unprocessable_entity}] = outcomes(ref, tenant)
    end

    # A message that is not an object makes Ecto reject the whole list, so there are no message
    # changesets. Each entry still counts, as unprocessable_entity.
    test "a list with entries that are not objects counts every entry as invalid", %{
      conn: conn,
      ref: ref,
      tenant: tenant
    } do
      {conn, lines} =
        with_log_lines(tenant, fn -> batch(conn, [message(), "oops", message(%{"payload" => oversized(tenant)})]) end)

      assert json_response(conn, 422) == %{"errors" => %{"messages" => ["is invalid"]}}
      assert lines == [changeset_line(%{messages: ["is invalid"]})]

      assert [
               %{transport: :http, outcome: :rejected, reason: :unprocessable_entity},
               %{outcome: :rejected, reason: :unprocessable_entity},
               %{outcome: :rejected, reason: :unprocessable_entity}
             ] = outcomes(ref, tenant)
    end

    test "an oversized message is rejected as payload_size_exceeded", %{conn: conn, ref: ref, tenant: tenant} do
      assert batch(conn, [message(%{"payload" => oversized(tenant)})]).status == 422

      assert [%{transport: :http, outcome: :rejected, reason: :payload_size_exceeded}] = outcomes(ref, tenant)
    end

    test "a suspended tenant rejects every message", %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | suspend: true})

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [message(), message()]) end)

      assert json_response(conn, 403) == %{"message" => "Tenant is suspended"}
      assert lines == []

      assert [
               %{outcome: :rejected, reason: :realtime_disabled_for_tenant},
               %{outcome: :rejected, reason: :realtime_disabled_for_tenant}
             ] = outcomes(ref, tenant)
    end

    test "a private-only tenant refuses a batch with a public message", %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | private_only: true})
      reject(&Authorization.get_write_authorizations/3)
      refute_events_counted(tenant)

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [private_message(), message()]) end)

      assert json_response(conn, 403) == %{"message" => "This project only allows private channels"}
      assert lines == []

      assert [
               %{outcome: :rejected, reason: :private_only},
               %{outcome: :rejected, reason: :private_only}
             ] = outcomes(ref, tenant)
    end

    test "a private-only tenant accepts a batch of permitted private messages",
         %{conn: conn, ref: ref, tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | private_only: true})
      permit_writes(true)

      assert batch(conn, [private_message(), private_message()]).status == 202

      assert [%{outcome: :success}, %{outcome: :success}] = outcomes(ref, tenant)
    end

    test "exceeding the rate limit rejects every message", %{conn: conn, ref: ref, tenant: tenant} do
      expect_events_rate(tenant, fn -> {:ok, %RateCounter{avg: tenant.max_events_per_second + 1}} end)

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [message(), message()]) end)

      assert json_response(conn, 429) == %{"message" => "You have exceeded your rate limit"}
      assert lines == []

      assert [
               %{outcome: :rejected, reason: :message_per_second_rate_limit_reached},
               %{outcome: :rejected, reason: :message_per_second_rate_limit_reached}
             ] = outcomes(ref, tenant)
    end

    test "a batch larger than the rate limit allows rejects every message", %{conn: conn, ref: ref, tenant: tenant} do
      expect_events_rate(tenant, fn -> {:ok, %RateCounter{avg: tenant.max_events_per_second - 1}} end)

      {conn, lines} = with_log_lines(tenant, fn -> batch(conn, [message(), message()]) end)

      assert json_response(conn, 429) == %{"message" => "Too many messages to broadcast, please reduce the batch size"}
      assert lines == []

      assert [
               %{transport: :http, outcome: :rejected, reason: :message_per_second_rate_limit_reached},
               %{outcome: :rejected, reason: :message_per_second_rate_limit_reached}
             ] = outcomes(ref, tenant)
    end

    test "a crash is one internal failure", %{conn: conn, ref: ref, tenant: tenant} do
      expect_events_rate(tenant, fn -> raise "boom" end)

      assert_raise_any(fn -> batch(conn, [message(), message()]) end)

      # The crash happens before the messages are known to be valid, so it counts once.
      assert [%{transport: :http, outcome: :internal_failure, reason: :error}] = outcomes(ref, tenant)
    end
  end

  # Requests that fail in a plug before the controller (bad JWT, unknown tenant, unsupported content
  # type) are not counted.
  describe "requests rejected before the controller" do
    test "a missing JWT is not counted", %{conn: conn, ref: ref, tenant: tenant} do
      conn = delete_req_header(conn, "authorization")

      assert single(conn).status == 401

      assert [] = outcomes(ref, tenant)
    end
  end

  # The exception type depends on how Phoenix wraps it, and only the outcome matters here.
  defp assert_raise_any(fun) do
    raised? =
      try do
        fun.()
        false
      rescue
        _ -> true
      end

    assert raised?, "expected the request to raise"
  end
end
