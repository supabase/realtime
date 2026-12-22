defmodule RealtimeWeb.RealtimeChannelTest do
  use RealtimeWeb.ChannelCase, async: true
  use Mimic

  setup :set_mimic_from_context

  import ExUnit.CaptureLog

  alias Phoenix.Channel.Server
  alias Phoenix.Socket

  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Connect
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.TokenBucket
  alias RealtimeWeb.ErrorCatalog.ClientError
  alias RealtimeWeb.RequestMetrics
  alias RealtimeWeb.UserSocket

  @request_event RequestMetrics.event()

  setup do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, db_conn} = Realtime.Database.connect(tenant, "realtime_test", :stop)
    Integrations.setup_postgres_changes(db_conn)
    GenServer.stop(db_conn)
    {:ok, tenant: tenant}
  end

  setup :rls_context

  describe "join - tenant not found" do
    # SDKs read the code before the first ":" of a join error reason. The code decides whether they retry,
    # back off, refresh the token or stop.
    @tag :client_contract
    test "sends disconnect to transport_pid and logs TenantNotFound", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _id ->
        {:error, :tenant_not_found}
      end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "TenantNotFound: " <> _}} = subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "TenantNotFound: Tenant with the given ID does not exist"
      assert_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end
  end

  describe "process flags" do
    test "max heap size is set for both transport and channel processes", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert Process.info(socket.transport_pid, :max_heap_size) ==
               {:max_heap_size, %{error_logger: true, include_shared_binaries: false, kill: true, size: 6_250_000}}

      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{})

      assert Process.info(socket.channel_pid, :max_heap_size) ==
               {:max_heap_size, %{error_logger: true, include_shared_binaries: false, kill: true, size: 6_250_000}}
    end

    test "fullsweep_after is set on channel process", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{})

      assert Process.info(socket.channel_pid, :fullsweep_after) ==
               {:fullsweep_after, :persistent_term.get({UserSocket, :websocket_fullsweep_after})}
    end

    test "channel process is labeled with the tenant and topic", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{})

      assert :proc_lib.get_label(socket.channel_pid) ==
               {RealtimeWeb.RealtimeChannel, tenant.external_id, "realtime:test"}
    end
  end

  describe "postgres changes" do
    test "subscribes to inserts", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [%{"event" => "INSERT", "schema" => "public", "table" => "test"}]
      }

      assert {:ok, reply, channel_socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{postgres_changes: [%{:id => sub_id, "event" => "INSERT", "schema" => "public", "table" => "test"}]} =
               reply

      assert_push "system",
                  %{message: "Subscribed to PostgreSQL", status: "ok", extension: "postgres_changes", channel: "test"},
                  5000

      assert_receive {@request_event, ^request_ref, _,
                      %{
                        tenant: ^tenant_id,
                        request: :postgres_changes,
                        transport: :ws,
                        outcome: :success,
                        reason: :none
                      }}

      # The outcome is recorded, so the backstop is gone
      assert Server.socket(channel_socket.channel_pid).assigns.pg_changes_backstop_ref == nil
      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :postgres_changes}}

      {:ok, conn} = Connect.lookup_or_start_connection(tenant.external_id)
      %{rows: [[id]]} = Postgrex.query!(conn, "insert into test (details) values ('test') returning id", [])

      assert_push "postgres_changes", %{data: data, ids: [^sub_id]}, 500

      # we encode and decode because the data is a Jason.Fragment
      assert %{
               "table" => "test",
               "type" => "INSERT",
               "record" => %{"details" => "test", "id" => ^id, "binary_data" => nil},
               "columns" => [
                 %{"name" => "id", "type" => "int4"},
                 %{"name" => "details", "type" => "text"},
                 %{"name" => "binary_data", "type" => "bytea"}
               ],
               "errors" => nil,
               "schema" => "public",
               "commit_timestamp" => _
             } = Jason.encode!(data) |> Jason.decode!()

      refute_receive %Socket.Message{}
      refute_receive %Socket.Reply{}
    end

    test "multiple subscriptions", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [
          %{"event" => "INSERT", "schema" => "public", "table" => "test"},
          %{"event" => "DELETE", "schema" => "public", "table" => "test"}
        ]
      }

      assert {:ok, reply, _socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{
               postgres_changes: [
                 %{:id => insert_sub_id, "event" => "INSERT", "schema" => "public", "table" => "test"},
                 %{
                   :id => delete_sub_id,
                   "event" => "DELETE",
                   "schema" => "public",
                   "table" => "test"
                 }
               ]
             } =
               reply

      assert_push "system",
                  %{message: "Subscribed to PostgreSQL", status: "ok", extension: "postgres_changes", channel: "test"},
                  5000

      {:ok, conn} = Connect.lookup_or_start_connection(tenant.external_id)
      # Insert, update and delete but update should not be received
      %{rows: [[id]]} = Postgrex.query!(conn, "insert into test (details) values ('test') returning id", [])
      Postgrex.query!(conn, "update test set details = 'test' where id = $1", [id])
      Postgrex.query!(conn, "delete from test where id = $1", [id])

      assert_push "postgres_changes", %{data: data, ids: [^insert_sub_id]}, 500

      # we encode and decode because the data is a Jason.Fragment
      assert %{
               "table" => "test",
               "type" => "INSERT",
               "record" => %{"details" => "test", "id" => ^id},
               "columns" => [
                 %{"name" => "id", "type" => "int4"},
                 %{"name" => "details", "type" => "text"},
                 %{"name" => "binary_data", "type" => "bytea"}
               ],
               "errors" => nil,
               "schema" => "public",
               "commit_timestamp" => _
             } = Jason.encode!(data) |> Jason.decode!()

      assert_push "postgres_changes", %{data: data, ids: [^delete_sub_id]}, 500

      # we encode and decode because the data is a Jason.Fragment
      assert %{
               "table" => "test",
               "type" => "DELETE",
               "old_record" => %{"id" => ^id},
               "columns" => [
                 %{"name" => "id", "type" => "int4"},
                 %{"name" => "details", "type" => "text"},
                 %{"name" => "binary_data", "type" => "bytea"}
               ],
               "errors" => nil,
               "schema" => "public",
               "commit_timestamp" => _
             } = Jason.encode!(data) |> Jason.decode!()

      refute_receive _any
    end

    # The postgres_changes error push has the system push format, and the channel stays open
    @tag :client_contract
    test "malformed subscription params", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [%{"event" => "*", "schema" => "public", "table" => "test", "filter" => "wrong"}]
      }

      assert {:ok, reply, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{postgres_changes: [%{"event" => "*", "schema" => "public", "table" => "test"}]} = reply

      assert_receive %Socket.Message{event: "system", payload: payload}, 3000

      assert Jason.encode!(payload) |> Jason.decode!() == %{
               "message" => "Error parsing `filter` params: [\"wrong\"]",
               "status" => "error",
               "extension" => "postgres_changes",
               "channel" => "test"
             }

      socket = Server.socket(socket.channel_pid)

      # It won't re-subscribe
      assert socket.assigns.pg_sub_ref == nil
    end

    test "invalid subscription table does not exist", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [%{"event" => "*", "schema" => "public", "table" => "doesnotexist"}]
      }

      assert {:ok, reply, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{postgres_changes: [%{"event" => "*", "schema" => "public", "table" => "doesnotexist"}]} = reply

      assert_push "system",
                  %{
                    message:
                      "Unable to subscribe to changes with given parameters. Please check Realtime is enabled for the given connect parameters: [event: *, schema: public, table: doesnotexist, filters: [], select: nil]",
                    status: "error",
                    extension: "postgres_changes",
                    channel: "test"
                  },
                  5000

      socket = Server.socket(socket.channel_pid)

      # It won't re-subscribe
      assert socket.assigns.pg_sub_ref == nil
    end

    test "invalid subscription column does not exist", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [
          %{"event" => "*", "schema" => "public", "table" => "test", "filter" => "notacolumn=eq.123"}
        ]
      }

      assert {:ok, reply, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{postgres_changes: [%{"event" => "*", "schema" => "public", "table" => "test"}]} = reply

      assert_push "system",
                  %{
                    message:
                      "Unable to subscribe to changes with given parameters. An exception happened so please check your connect parameters: [event: *, schema: public, table: test, filters: [{\"notacolumn\", \"eq\", \"123\", false}], select: nil]. Exception: ERROR P0001 (raise_exception) invalid column for filter notacolumn",
                    status: "error",
                    extension: "postgres_changes",
                    channel: "test"
                  },
                  5000

      socket = Server.socket(socket.channel_pid)

      # It won't re-subscribe
      assert socket.assigns.pg_sub_ref == nil
    end

    test "connection error", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "postgres_changes" => [%{"event" => "*", "schema" => "public", "table" => "test"}]
      }

      conn = spawn(fn -> :ok end)
      # Let's set the subscription manager conn to be a pid that is no more

      assert {:ok, reply, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert %{postgres_changes: [%{"event" => "*", "schema" => "public", "table" => "test"}]} = reply

      assert_push "system",
                  %{
                    message: "Subscribed to PostgreSQL",
                    status: "ok",
                    extension: "postgres_changes",
                    channel: "test"
                  },
                  5000

      {:ok, manager_pid, _conn} = Extensions.PostgresCdcRls.get_manager_conn(tenant.external_id)
      Extensions.PostgresCdcRls.update_meta(tenant.external_id, manager_pid, conn)

      assert {:ok, _reply, socket} = subscribe_and_join(socket, "realtime:test_fail", %{"config" => config})

      assert_push "system",
                  %{message: message, status: "error", extension: "postgres_changes", channel: "test_fail"},
                  5000

      assert message == "Too many database timeouts"
      socket = Server.socket(socket.channel_pid)

      # It will try again in the future
      assert socket.assigns.pg_sub_ref != nil
    end

    test "a retryable subscribe error logs the code and the error, pushes the error and retries", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      stub(Extensions.PostgresCdcRls.Subscriptions, :create, fn _conn,
                                                                _publication,
                                                                _subscription_list,
                                                                _manager,
                                                                _caller ->
        {:error, {:database_timeout, %Postgrex.Error{postgres: %{code: :query_canceled}}}}
      end)

      log =
        capture_log(fn ->
          assert {:ok, _reply, socket} = join_postgres_changes(tenant, %{"log_level" => "warning"})

          assert_push "system",
                      %{
                        message: "Too many database timeouts",
                        status: "error",
                        extension: "postgres_changes",
                        channel: "test"
                      },
                      5000

          assert Server.socket(socket.channel_pid).assigns.pg_sub_ref != nil

          # The first push decides the outcome
          assert_receive {@request_event, ^request_ref, _,
                          %{
                            tenant: ^tenant_id,
                            request: :postgres_changes,
                            outcome: :upstream_failure,
                            reason: :postgres_changes_database_timeout
                          }}

          # The retry, here sent at once, succeeds and records nothing more
          stub(Extensions.PostgresCdcRls, :handle_after_connect, fn _, _, _, _ -> {:ok, []} end)
          send(socket.channel_pid, :postgres_subscribe)

          assert_push "system",
                      %{message: "Subscribed to PostgreSQL", status: "ok", extension: "postgres_changes"},
                      5000

          refute_receive {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :postgres_changes}}
        end)

      assert log =~ "PostgresChangesDatabaseTimeout: Too many database timeouts"
    end

    test "a fatal subscribe error is not logged below the warning log level but is still pushed", %{tenant: tenant} do
      stub(Extensions.PostgresCdcRls, :handle_after_connect, fn _, _, _, _ ->
        {:error, {:malformed_subscription_params, "bad params"}}
      end)

      log =
        capture_log(fn ->
          assert {:ok, _reply, socket} = join_postgres_changes(tenant)

          assert_push "system",
                      %{message: "bad params", status: "error", extension: "postgres_changes", channel: "test"},
                      5000

          assert Server.socket(socket.channel_pid).assigns.pg_sub_ref == nil
        end)

      refute log =~ "bad params"
    end

    test "an exception while subscribing logs UnableToSubscribeToPostgres, pushes the exception and retries", %{
      tenant: tenant
    } do
      stub(Extensions.PostgresCdcRls, :handle_connect, fn _ -> raise "boom" end)

      log =
        capture_log(fn ->
          assert {:ok, _reply, socket} = join_postgres_changes(tenant, %{"log_level" => "warning"})

          assert_push "system",
                      %{
                        message: ~s(%RuntimeError{message: "boom"}),
                        status: "error",
                        extension: "postgres_changes",
                        channel: "test"
                      },
                      5000

          assert Server.socket(socket.channel_pid).assigns.pg_sub_ref != nil
        end)

      assert log =~ ~s(UnableToSubscribeToPostgres: %RuntimeError{message: "boom"})
    end

    test "a subscribe attempt without a connection logs ReconnectSubscribeToPostgres, pushes nothing and retries", %{
      tenant: tenant
    } do
      test_pid = self()

      stub(Extensions.PostgresCdcRls, :handle_connect, fn _ ->
        send(test_pid, :connect_attempted)
        nil
      end)

      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      log =
        capture_log(fn ->
          assert {:ok, _reply, socket} = join_postgres_changes(tenant, %{"log_level" => "warning"})

          # The second attempt starts after the first attempt has logged and scheduled the retry
          assert_receive :connect_attempted, 5000
          assert_receive :connect_attempted, 5000

          refute_push "system", _
          assert Server.socket(socket.channel_pid).assigns.pg_sub_ref != nil

          # The client sees no push, so only the backstop records the outcome
          refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :postgres_changes}}

          backstop_ref = Server.socket(socket.channel_pid).assigns.pg_changes_backstop_ref

          assert Process.read_timer(backstop_ref) <=
                   Application.fetch_env!(:realtime, :postgres_changes_wait_max_timeout)

          # The test fires the backstop at once instead of waiting for the deadline
          send(socket.channel_pid, :pg_changes_backstop)

          assert_receive {@request_event, ^request_ref, _,
                          %{
                            tenant: ^tenant_id,
                            request: :postgres_changes,
                            transport: :ws,
                            outcome: :upstream_failure,
                            reason: :postgres_changes_subscribe_timeout
                          }}

          # The backstop does not change what the client sees
          refute_push "system", _
          assert Server.socket(socket.channel_pid).assigns.pg_changes_backstop_ref == nil
        end)

      assert log =~ "ReconnectSubscribeToPostgres: Re-connecting to PostgreSQL with params: "
    end

    test "wait rejects the join when the subscription is not established in time", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      expect(Extensions.PostgresCdcRls, :handle_connect, 2, fn _ -> nil end)

      assert {:error,
              %{
                reason:
                  "PostgresChangesSubscribeTimeout: Timed out after 100ms waiting for the postgres_changes subscription"
              }} = join_waiting_for_postgres_changes(tenant, %{"wait" => true, "timeout" => 100})

      # The join and the subscribe both failed for the client, so each records the error
      for request <- [:join, :postgres_changes] do
        assert_received {@request_event, ^request_ref, _,
                         %{
                           tenant: ^tenant_id,
                           request: ^request,
                           transport: :ws,
                           outcome: :upstream_failure,
                           reason: :postgres_changes_subscribe_timeout
                         }}

        refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: ^request}}
      end
    end

    test "does not count a channel whose postgres_changes join is rejected", %{tenant: tenant} do
      expect(Extensions.PostgresCdcRls, :handle_connect, 2, fn _ -> nil end)

      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert {:error, %{reason: "PostgresChangesSubscribeTimeout: " <> _}} =
               subscribe_and_join(socket, "realtime:test", %{
                 "config" => %{
                   "postgres_changes" => [%{"event" => "INSERT", "schema" => "public"}],
                   "postgres_changes_options" => %{"wait" => true, "timeout" => 100}
                 }
               })

      assert Process.alive?(socket.transport_pid)
      refute Realtime.UsersCounter.already_counted?(socket.transport_pid, tenant.external_id)
    end

    test "wait does not start a connect attempt once the timeout has passed", %{tenant: tenant} do
      expect(Extensions.PostgresCdcRls, :handle_connect, fn _ ->
        Process.sleep(300)
        nil
      end)

      assert {:error, %{reason: "PostgresChangesSubscribeTimeout: " <> _}} =
               join_waiting_for_postgres_changes(tenant, %{"wait" => true, "timeout" => 200})
    end

    test "wait lets an in-flight subscription attempt finish before rejecting the join", %{tenant: tenant} do
      test_pid = self()
      stub(Extensions.PostgresCdcRls, :handle_connect, fn _ -> {:ok, {test_pid, test_pid}} end)

      expect(Extensions.PostgresCdcRls, :handle_after_connect, fn _, _, _, _ ->
        Process.sleep(300)
        {:error, :boom}
      end)

      {elapsed, result} =
        :timer.tc(
          fn -> join_waiting_for_postgres_changes(tenant, %{"wait" => true, "timeout" => 200}) end,
          :millisecond
        )

      assert {:error, %{reason: "PostgresChangesSubscribeTimeout: " <> _}} = result
      assert elapsed >= 300
    end

    test "wait retries a transient subscribe failure until it succeeds", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      expect(Extensions.PostgresCdcRls, :handle_after_connect, fn _, _, _, _ ->
        {:error, :database_timeout}
      end)

      expect(Extensions.PostgresCdcRls, :handle_after_connect, fn _, _, _, _ -> {:ok, []} end)

      assert {:ok, _reply, _socket} = join_waiting_for_postgres_changes(tenant, %{"wait" => true, "timeout" => 5_000})

      assert_push "system", %{message: "Subscribed to PostgreSQL", status: "ok", extension: "postgres_changes"}, 5000

      # The failed attempt is not pushed, so the success is the only outcome
      assert_receive {@request_event, ^request_ref, _,
                      %{
                        tenant: ^tenant_id,
                        request: :postgres_changes,
                        transport: :ws,
                        outcome: :success,
                        reason: :none
                      }}

      refute_receive {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :postgres_changes}}
    end

    test "wait does not gate a join without postgres_changes bindings", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      reject(&Extensions.PostgresCdcRls.handle_connect/1)

      assert {:ok, %{postgres_changes: []}, socket} =
               join_waiting_for_postgres_changes(tenant, %{"wait" => true, "timeout" => 100}, [])

      # A join without bindings has no subscribe, so it has no outcome to record and no backstop
      assert Map.get(Server.socket(socket.channel_pid).assigns, :pg_changes_backstop_ref) == nil
      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :postgres_changes}}
    end

    test "join is not gated when wait is not requested", %{tenant: tenant} do
      reject(&Extensions.PostgresCdcRls.handle_connect/1)

      assert {:ok, _reply, _socket} = join_waiting_for_postgres_changes(tenant, %{"wait" => false})
    end
  end

  describe "broadcast" do
    @describetag policies: [:authenticated_all_topic_read]

    test "send-only broadcasts restart an idle events rate counter", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"broadcast" => %{"ack" => true, "self" => false}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      args = Tenants.events_per_second_rate(tenant)
      [{pid, _}] = Registry.lookup(Realtime.Registry.Unique, {RateCounter, :rate_counter, args.id})
      assert {:ok, %RateCounter{sum: 0}} = RateCounterHelper.tick!(args)
      monitor = Process.monitor(pid)
      send(pid, :idle_shutdown)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      assert_eventually RateCounter.find(args.id) == {:error, :not_found}, timeout: 3_000

      for value <- 1..3 do
        ref = push(socket, "broadcast", %{"event" => "message", "payload" => %{"value" => value}})
        assert_reply ref, :ok, %{}
      end

      Server.socket(socket.channel_pid)
      assert {:ok, %RateCounter{}} = RateCounter.find(args.id)
      assert {:ok, %RateCounter{sum: 3}} = RateCounterHelper.tick!(args)
    end

    test "a null private flag joins a public channel that sends broadcasts", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"private" => nil, "broadcast" => %{"ack" => true, "self" => true}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{"hello" => "world"}})

      assert_reply ref, :ok, %{}
      assert_receive %Socket.Message{event: "broadcast", payload: %{"payload" => %{"hello" => "world"}}}
    end

    @tag :client_contract
    test "a failed broadcast replies with the error when the channel acknowledges broadcasts", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"broadcast" => %{"ack" => true}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      ref = push(socket, "broadcast", oversized_broadcast(tenant))

      assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: %{error: :payload_size_exceeded}}, 500

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :broadcast, outcome: :rejected, reason: :payload_size_exceeded}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :broadcast}}
    end

    # The same payload fails in the test above
    @tag :client_contract
    test "a failed broadcast sends no reply when the channel does not acknowledge broadcasts", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"broadcast" => %{"ack" => false}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      ref = push(socket, "broadcast", oversized_broadcast(tenant))

      # The channel replies before it handles the next message, so a reply is in the mailbox by now
      :sys.get_state(socket.channel_pid)
      refute_received %Socket.Reply{ref: ^ref}

      # The channel records the outcome before it handles the next message
      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :broadcast, outcome: :rejected, reason: :payload_size_exceeded}}
    end

    # The channel sends this reply with Phoenix.Channel.reply/2 when Realtime.Messages returns the result,
    # not as the return value of handle_in/3.
    @tag :client_contract
    test "a failed persisted broadcast replies with only an error key holding a string when the result comes later",
         %{tenant: tenant} do
      {:ok, db_conn} = Realtime.Database.connect(tenant, "realtime_test", :stop)

      create_rls_policies(
        db_conn,
        [:authenticated_read_broadcast, :authenticated_write_broadcast, :authenticated_write_persistence],
        %{topic: "test"}
      )

      GenServer.stop(db_conn)

      stub(Realtime.Messages, :persist, fn _conn, _tenant_id, _topic, _event, _payload, opts ->
        {pid, tag} = Keyword.fetch!(opts, :reply_to)
        send(pid, {tag, {:error, :persistence_failed}})
        :ok
      end)

      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"private" => true, "broadcast" => %{"ack" => true}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      ref = push(socket, "broadcast", {"my_event", :json, ~s({"a":"b"}), %{"persist" => %{}}})

      assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: payload}, 1000
      assert Jason.encode!(payload) |> Jason.decode!() == %{"error" => "persistence_failed"}
    end

    test "a crash while handling a broadcast records an internal failure", %{tenant: tenant} do
      # The channel is linked to the test process
      Process.flag(:trap_exit, true)
      tenant_id = tenant.external_id
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      config = %{"private" => true, "broadcast" => %{"ack" => true}}

      assert {:ok, _, %Socket{channel_pid: channel_pid} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"config" => config})

      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> raise "boom" end)

      capture_log(fn ->
        push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})
        assert_process_down(channel_pid)
      end)

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :broadcast, outcome: :internal_failure, reason: :error}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :broadcast}}
    end

    test "a message of an unknown type records nothing", %{tenant: tenant} do
      tenant_id = tenant.external_id
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => %{}})

      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      push(socket, "unknown_type", %{})
      :sys.get_state(socket.channel_pid)

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id}}
    end

    test "broadcast map payload", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "broadcast" => %{"self" => true}
      }

      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      push(socket, "broadcast", %{"event" => "my_event", "payload" => %{"hello" => "world"}})

      assert_receive %Phoenix.Socket.Message{
        topic: "realtime:test",
        event: "broadcast",
        payload: %{"event" => "my_event", "payload" => %{"hello" => "world"}}
      }

      # The channel does not acknowledge broadcasts, so the success has no reply
      assert_receive {@request_event, ^request_ref, _,
                      %{tenant: ^tenant_id, request: :broadcast, transport: :ws, outcome: :success, reason: :none}}

      refute_receive {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :broadcast}}
    end

    test "broadcast non-map payload", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{
        "broadcast" => %{"self" => true}
      }

      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      push(socket, "broadcast", "not a map")

      assert_receive %Phoenix.Socket.Message{
        topic: "realtime:test",
        event: "broadcast",
        payload: "not a map"
      }
    end

    @tag :client_contract
    test "wrong replay params", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{
        "private" => true,
        "broadcast" => %{
          "replay" => %{"limit" => "not a number", "since" => :erlang.system_time(:millisecond) - 5 * 60000}
        }
      }

      log =
        capture_log(fn ->
          assert {:error, %{reason: "UnableToReplayMessages: Replay params are not valid"}} =
                   subscribe_and_join(socket, "realtime:test", %{"config" => config})
        end)

      assert log =~ "UnableToReplayMessages: Replay params are not valid"

      config = %{
        "private" => true,
        "broadcast" => %{
          "replay" => %{"limit" => 1, "since" => "not a number"}
        }
      }

      assert {:error, %{reason: "UnableToReplayMessages: Replay params are not valid"}} =
               subscribe_and_join(socket, "realtime:test", %{"config" => config})
    end

    test "replay params fall back to the schema defaults when omitted", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      %{id: message_id} =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.shift(minute: -1),
          "event" => "only",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "only"}
        })

      # An empty replay map is valid and defaults to schema
      config = %{"private" => true, "broadcast" => %{"replay" => %{}}}

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert_receive %Phoenix.Socket.Message{
        event: "broadcast",
        payload: %{"event" => "only", "meta" => %{"id" => ^message_id, "replayed" => true}}
      }
    end

    test "replay limit defaults to the schema default when only since is given", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      for i <- 1..3 do
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.shift(minute: -i),
          "event" => "event_#{i}",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => i}
        })
      end

      # `since` is an epoch timestamp in milliseconds, so all three messages are within the window.
      five_minutes_ago = DateTime.utc_now() |> DateTime.shift(minute: -5) |> DateTime.to_unix(:millisecond)

      config = %{"private" => true, "broadcast" => %{"replay" => %{"since" => five_minutes_ago}}}

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      # All three are under the default limit, so all three replay.
      for event <- ["event_3", "event_2", "event_1"] do
        assert_receive %Phoenix.Socket.Message{
          event: "broadcast",
          payload: %{"event" => ^event, "meta" => %{"replayed" => true}}
        }
      end
    end

    test "failure to replay", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{
        "private" => true,
        "broadcast" => %{
          "replay" => %{"limit" => 12, "since" => :erlang.system_time(:millisecond) - 5 * 60000}
        }
      }

      Authorization
      |> expect(:get_read_authorizations, fn _, _, _, _ ->
        {:ok,
         %Authorization.Policies{
           broadcast: %Authorization.Policies.BroadcastPolicies{read: true, write: nil}
         }}
      end)

      # Broken database connection
      conn = spawn(fn -> :ok end)
      Connect.lookup_or_start_connection(tenant.external_id)
      {:ok, _} = :syn.update_registry(Connect, tenant.external_id, fn _pid, meta -> %{meta | conn: conn} end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "UnableToReplayMessages: Realtime was unable to replay messages"}} =
                   subscribe_and_join(socket, "realtime:test", %{"config" => config})
        end)

      assert log =~ "UnableToReplayMessages: Realtime was unable to replay messages"
    end

    test "replay messages on public topic not allowed", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{
        "broadcast" => %{"replay" => %{"limit" => 2, "since" => :erlang.system_time(:millisecond) - 5 * 60000}}
      }

      log =
        capture_log(fn ->
          assert {
                   :error,
                   %{reason: "UnableToReplayMessages: Replay is not allowed for public channels"}
                 } = subscribe_and_join(socket, "realtime:test", %{"config" => config})
        end)

      assert log =~ "UnableToReplayMessages: Replay is not allowed for public channels"

      refute_receive %Socket.Message{}
      refute_receive %Socket.Reply{}
    end

    @tag policies: [:authenticated_all_topic_read]
    test "replay messages on private topic", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      # Old message
      message_fixture(tenant, %{
        "private" => true,
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :day),
        "event" => "old",
        "extension" => "broadcast",
        "topic" => "test",
        "payload" => %{"value" => "old"}
      })

      %{id: message1_id} =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute),
          "event" => "first",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "first"}
        })

      %{id: message2_id} =
        message_fixture(tenant, %{
          "private" => true,
          "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-2, :minute),
          "event" => "second",
          "extension" => "broadcast",
          "topic" => "test",
          "payload" => %{"value" => "second"}
        })

      # This one should not be received because of the limit
      message_fixture(tenant, %{
        "private" => true,
        "inserted_at" => NaiveDateTime.utc_now() |> NaiveDateTime.add(-3, :minute),
        "event" => "third",
        "extension" => "broadcast",
        "topic" => "test",
        "payload" => %{"value" => "third"}
      })

      config = %{
        "private" => true,
        "broadcast" => %{"replay" => %{"limit" => 2, "since" => :erlang.system_time(:millisecond) - 5 * 60000}}
      }

      replay = [:realtime, :broadcast, :replay]
      joins = [:realtime, :channel, :joins]
      read_check = [:realtime, :tenants, :read_authorization_check]
      ref = :telemetry_test.attach_event_handlers(self(), [replay, joins, read_check])
      tenant_id = tenant.external_id

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      assert_receive {^read_check, ^ref, _, %{tenant: ^tenant_id, tenant_region: "us-east-1"}}
      assert_receive {^joins, ^ref, %{count: 1}, %{tenant: ^tenant_id, tenant_region: "us-east-1"}}
      assert_receive {^replay, ^ref, %{messages: 2}, %{tenant: ^tenant_id, tenant_region: "us-east-1"}}

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "broadcast",
        payload: %{
          "event" => "first",
          "meta" => %{"id" => ^message1_id, "replayed" => true},
          "payload" => %{"value" => "first"},
          "type" => "broadcast"
        }
      }

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "broadcast",
        payload: %{
          "event" => "second",
          "meta" => %{"id" => ^message2_id, "replayed" => true},
          "payload" => %{"value" => "second"},
          "type" => "broadcast"
        }
      }

      refute_receive %Socket.Message{}
    end

    # The other connect errors are tested in BroadcastHandlerTest. This one checks that handle_in/3 reaches them.
    test "private broadcast with ack but Connect had the tenant database unavailable", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{"config" => %{"private" => true, "broadcast" => %{"ack" => true}}}
      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", config)

      log =
        capture_log(fn ->
          expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :tenant_database_unavailable} end)
          allow(Connect, self(), channel_pid)

          ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{"hello" => "world"}})
          assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: %{error: :unable_to_connect_to_project}}, 500
        end)

      assert log =~ "UnableToConnectToProject: Realtime was unable to connect to the project database"
    end
  end

  describe "broadcast error logs" do
    @describetag policies: [:authenticated_all_topic_read]

    setup %{tenant: tenant} do
      telemetry_ref = :telemetry_test.attach_event_handlers(self(), [[:realtime, :channel, :error]])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{"config" => %{"private" => true, "broadcast" => %{"ack" => true}}}
      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", config)

      {:ok, socket: socket, channel_pid: channel_pid, telemetry_ref: telemetry_ref, tenant_id: tenant.external_id}
    end

    # The errors that the write authorization query returns
    for {error, code, line} <- [
          {{:error, :rls_policy_error, %Postgrex.Error{message: "test error"}}, "RlsPolicyError",
           ~s(RlsPolicyError: %Postgrex.Error{)},
          {{:error, :query_canceled, "timeout"}, "QueryCanceled", "QueryCanceled: timeout"},
          {{:error, :missing_partition}, "MissingPartition",
           "MissingPartition: Realtime was unable to find the expected messages partition"},
          {{:error, :tenant_database_unavailable}, "UnableToConnectToProject",
           "UnableToConnectToProject: Realtime was unable to connect to the project database"},
          {{:error, :something_unexpected}, "UnableToSetPolicies", "UnableToSetPolicies: :something_unexpected"},
          # No log line came from this error before
          {{:error, :increase_connection_pool}, "IncreaseConnectionPool",
           "IncreaseConnectionPool: Please increase your connection pool size"}
        ] do
      test "#{code} from the write authorization logs one line", %{socket: socket, channel_pid: channel_pid} do
        expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> unquote(Macro.escape(error)) end)
        allow(Authorization, self(), channel_pid)

        log = push_failed_broadcast(socket)

        assert log =~ unquote(line)
        assert log_count(log, unquote(code)) == 1
      end
    end

    # The errors that the database connection lookup returns
    for {error, code, line} <- [
          {{:error, :tenant_database_unavailable}, "UnableToConnectToProject",
           "UnableToConnectToProject: Realtime was unable to connect to the project database"},
          {{:error, :tenant_db_too_many_connections}, "DatabaseLackOfConnections",
           "DatabaseLackOfConnections: :tenant_db_too_many_connections"},
          {{:error, :connect_rate_limit_reached}, "DatabaseConnectionRateLimitReached",
           "DatabaseConnectionRateLimitReached: :connect_rate_limit_reached"},
          {{:error, :initializing}, "InitializingProjectConnection", "InitializingProjectConnection: :initializing"},
          {{:error, :tenant_database_connection_initializing}, "InitializingProjectConnection",
           "InitializingProjectConnection: :tenant_database_connection_initializing"},
          {{:error, :rpc_error, :timeout}, "UnableToHandleBroadcast", "UnableToHandleBroadcast: :timeout"},
          {{:error, :something_unexpected}, "UnableToHandleBroadcast", "UnableToHandleBroadcast: :something_unexpected"}
        ] do
      test "#{inspect(error)} from the connection lookup logs one #{code} line",
           %{socket: socket, channel_pid: channel_pid} do
        expect(Connect, :lookup_or_start_connection, fn _ -> unquote(Macro.escape(error)) end)
        allow(Connect, self(), channel_pid)

        log = push_failed_broadcast(socket)

        assert log =~ unquote(line)
        assert log_count(log, unquote(code)) == 1
      end
    end

    test "an invalid persist ttl logs one line", %{socket: socket} do
      payload = {"my_event", :json, ~s({"a":"b"}), %{"persist" => %{"ttl" => 0}}}

      log = push_failed_broadcast(socket, payload)

      assert log =~ "PersistenceInvalidTtl: persist ttl must be a positive integer of seconds from 1 to"
      assert log_count(log, "PersistenceInvalidTtl") == 1
    end

    test "a payload with an encoding that cannot be persisted logs one line", %{tenant: tenant, socket: socket} do
      {:ok, db_conn} = Realtime.Database.connect(tenant, "realtime_test", :stop)

      create_rls_policies(
        db_conn,
        [:authenticated_read_broadcast, :authenticated_write_broadcast, :authenticated_write_persistence],
        %{topic: "test"}
      )

      GenServer.stop(db_conn)

      payload = {"my_event", :text, "a text payload", %{"persist" => %{}}}

      log = push_failed_broadcast(socket, payload)

      assert log =~ "UnableToPersistMessage: {:error, :unsupported_payload}"
      assert log_count(log, "UnableToPersistMessage") == 1
    end

    test "a write authorization error logs with the socket metadata and emits the channel error telemetry", context do
      %{socket: socket, channel_pid: channel_pid, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      expect(Authorization, :get_write_authorizations, fn _, _, _, _ -> {:error, :query_canceled, "timeout"} end)
      allow(Authorization, self(), channel_pid)

      log = push_failed_broadcast(socket)

      assert log =~ "error_code=QueryCanceled"
      assert log =~ "external_id=#{tenant_id}"
      assert log =~ "project=#{tenant_id}"
      assert log =~ "exp="

      assert_received {[:realtime, :channel, :error], ^telemetry_ref, %{count: 1},
                       %{code: "QueryCanceled", tenant: ^tenant_id}}
    end

    defp push_failed_broadcast(socket, payload \\ %{"event" => "my_event", "payload" => %{"a" => "b"}}) do
      capture_log(fn ->
        ref = push(socket, "broadcast", payload)
        assert_receive %Socket.Reply{ref: ^ref, status: :error}, 500
      end)
    end

    # Every log line of the error code has this metadata
    defp log_count(log, code), do: length(String.split(log, "error_code=#{code}")) - 1
  end

  describe "presence" do
    test "presence state event is counted", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"config" => %{"presence" => %{"enabled" => true}}})

      assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state", payload: %{}}

      tenant_id = tenant.external_id

      assert {:ok, %RateCounter{id: {:channel, :presence_events, ^tenant_id}, bucket: bucket}} =
               RateCounterHelper.tick!(socket.assigns.presence_rate_counter)

      # presence_state
      assert Enum.sum(bucket) == 1
    end

    @tag :client_contract
    test "client rate limit blocks calls over the limit and shuts down channel", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{"config" => %{"presence" => %{"enabled" => true, "key" => "user_id"}}}
      assert {:ok, _, %Socket{channel_pid: channel_pid} = socket} = subscribe_and_join(socket, "realtime:test", config)

      assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state", payload: %{}}

      # Make 5 presence calls (at the default limit)
      for i <- 1..5 do
        ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => i}})
        assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500
      end

      log =
        capture_log(fn ->
          # 6th call should cause channel shutdown
          push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => 6}})

          assert_receive %Socket.Message{
                           topic: "realtime:test",
                           event: "system",
                           payload: %{
                             message: "Client presence rate limit exceeded",
                             status: "error",
                             extension: "system",
                             channel: "test"
                           }
                         },
                         500

          assert_process_down(channel_pid)
        end)

      assert_presence_log(log, tenant, "ClientPresenceRateLimitReached: Client presence rate limit exceeded")
      assert log =~ "ChannelShutdown: Client presence rate limit exceeded"
    end

    @tag policies: [:authenticated_all_topic_read]
    test "client rate limit counts tracks denied by the presence write policy", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{"config" => %{"private" => true, "presence" => %{"enabled" => true}}}
      assert {:ok, _, %Socket{channel_pid: channel_pid} = socket} = subscribe_and_join(socket, "realtime:test", config)

      expect(Authorization, :get_write_authorizations, 1, fn policies, db_conn, context, extension ->
        assert extension == :presence
        call_original(Authorization, :get_write_authorizations, [policies, db_conn, context, extension])
      end)

      allow(Authorization, self(), channel_pid)

      capture_log(fn ->
        for i <- 1..5 do
          ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => i}})
          assert_receive %Socket.Reply{ref: ^ref, status: :error}, 500
        end

        push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => 6}})

        assert_receive %Socket.Message{
                         topic: "realtime:test",
                         event: "system",
                         payload: %{message: "Client presence rate limit exceeded", status: "error"}
                       },
                       500
      end)

      assert_process_down(channel_pid)
    end

    test "client rate limits are independent per connection", %{tenant: tenant} do
      jwt1 = Generators.generate_jwt_token(tenant)
      jwt2 = Generators.generate_jwt_token(tenant)

      {:ok, %Socket{} = socket1} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt1))
      {:ok, %Socket{} = socket2} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt2))

      config = %{"config" => %{"presence" => %{"key" => "user_id"}}}

      assert {:ok, _, %Socket{channel_pid: channel_pid1} = socket1} =
               subscribe_and_join(socket1, "realtime:test1", config)

      assert {:ok, _, %Socket{} = socket2} = subscribe_and_join(socket2, "realtime:test2", config)

      # Exhaust rate limit for socket1
      for i <- 1..5 do
        ref = push(socket1, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => i}})
        assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500
      end

      # socket1's 6th call should cause shutdown
      push(socket1, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => 6}})

      assert_receive %Socket.Message{
                       topic: "realtime:test1",
                       event: "system",
                       payload: %{
                         message: "Client presence rate limit exceeded",
                         status: "error",
                         extension: "system",
                         channel: "test1"
                       }
                     },
                     500

      assert_process_down(channel_pid1)

      # socket2 should still work (independent rate limit)
      ref = push(socket2, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"call" => 1}})
      assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500
    end

    @tag :client_contract
    test "presence track closes on high payload size", %{tenant: tenant} do
      topic = "realtime:test"
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, topic, %{"config" => %{"presence" => %{"enabled" => true}}})

      assert_receive %Phoenix.Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      payload = %{
        type: "presence",
        event: "TRACK",
        payload: %{name: "realtime_presence_96", t: 1814.7000000029802, content: String.duplicate("a", 3_500_000)}
      }

      # The channel pushes the system message, then logs, then stops
      {payload, log} =
        with_log(fn ->
          push(socket, "presence", payload)
          assert_receive %Phoenix.Socket.Message{event: "system", payload: payload, topic: ^topic}, 500
          assert_process_down(socket.channel_pid)
          payload
        end)

      assert Jason.encode!(payload) |> Jason.decode!() == %{
               "extension" => "system",
               "message" => "Track message size exceeded",
               "status" => "error",
               "channel" => "test"
             }

      assert log =~ "ChannelShutdown: Track message size exceeded"
    end

    # Every presence failure other than a non-map track payload replies with an empty response
    @tag :client_contract
    test "presence failure without a reason replies with an empty response", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"config" => %{"presence" => %{"enabled" => true}}})

      assert_receive %Phoenix.Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      {payload, log} =
        with_log(fn ->
          ref = push(socket, "presence", %{"type" => "presence", "event" => "unknown"})
          assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: payload}, 500
          payload
        end)

      assert payload == %{}
      assert_presence_log(log, tenant, "UnknownPresenceEvent: unknown")
    end

    test "an unknown presence event logs only the first 64 characters of the event", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"config" => %{"presence" => %{"enabled" => true}}})

      assert_receive %Phoenix.Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      event = String.duplicate("a", 64) <> String.duplicate("b", 100)

      log =
        capture_log(fn ->
          ref = push(socket, "presence", %{"type" => "presence", "event" => event})
          assert_receive %Socket.Reply{ref: ^ref, status: :error}, 500
        end)

      # Nothing of the event follows the first 64 characters
      assert log =~ ~r/\[error\] UnknownPresenceEvent: a{64}(?![ab])/
    end

    @tag :client_contract
    test "presence track with non-map payload replies with error and keeps socket alive", %{tenant: tenant} do
      topic = "realtime:test"
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, topic, %{"config" => %{"presence" => %{"enabled" => true}}})

      assert_receive %Phoenix.Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      {payload, log} =
        with_log(fn ->
          ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => "not a map"})
          assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: payload}, 500
          payload
        end)

      assert Jason.encode!(payload) |> Jason.decode!() == %{"reason" => "Presence track payload must be a map"}
      assert_presence_log(log, tenant, "InvalidPresencePayload: Presence track payload must be a map")

      assert_received {@request_event, ^request_ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :presence,
                         transport: :ws,
                         outcome: :rejected,
                         reason: :invalid_presence_payload
                       }}

      ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
      assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :presence, transport: :ws, outcome: :success, reason: :none}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :presence}}
    end

    test "a crash while handling a presence message records an internal failure", %{tenant: tenant} do
      # The channel is linked to the test process
      Process.flag(:trap_exit, true)
      tenant_id = tenant.external_id
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{channel_pid: channel_pid} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"config" => %{"presence" => %{"enabled" => true}}})

      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      expect(Realtime.Presence, :track, fn _pid, _tenant, _topic, _key, _meta -> raise "boom" end)

      capture_log(fn ->
        push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
        assert_process_down(channel_pid)
      end)

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :presence, outcome: :internal_failure, reason: :error}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :presence}}
    end

    test "presence track with same payload does nothing", %{tenant: tenant} do
      topic = "realtime:test"
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, topic, %{config: %{presence: %{enabled: true, key: "my_key"}}})

      assert_receive %Phoenix.Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      payload = %{type: "presence", event: "TRACK", payload: %{"hello" => "world"}}

      push(socket, "presence", payload)

      assert_receive %Socket.Reply{payload: %{}, topic: "realtime:test", status: :ok}, 500

      assert_receive %Socket.Message{
                       payload: %{
                         joins: %{"my_key" => %{metas: [%{:phx_ref => _, "hello" => "world"}]}},
                         leaves: %{}
                       },
                       topic: "realtime:test",
                       event: "presence_diff"
                     },
                     500

      push(socket, "presence", payload)

      assert_receive %Socket.Reply{payload: %{}, topic: "realtime:test", status: :ok}, 500
      # no presence_diff this time

      refute_receive %Socket.Message{}
      refute_receive %Socket.Reply{}
    end

    test "presence is disabled when tenant has presence_enabled false and client does not override", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", %{})

      refute_receive %Socket.Message{event: "presence_state"}, 200
      assert socket.assigns.presence_enabled? == false
    end

    test "presence is enabled when client explicitly enables it even if tenant flag is false", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      config = %{"config" => %{"presence" => %{"enabled" => true}}}

      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", config)

      assert_receive %Socket.Message{event: "presence_state"}, 500
      assert socket.assigns.presence_enabled? == true
    end

    test "presence defaults to tenant flag when client does not specify", %{tenant: tenant} do
      {:ok, tenant} =
        Realtime.Api.update_tenant_by_external_id(tenant.external_id, %{"presence_enabled" => true})

      Realtime.Tenants.Cache.update_cache(tenant)

      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", %{})

      assert_receive %Socket.Message{event: "presence_state"}, 500
      assert socket.assigns.presence_enabled? == true
    end

    @tag policies: [:authenticated_all_topic_read]
    test "private presence track but Connect had an RPC error", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      config = %{"config" => %{"private" => true, "presence" => %{"enabled" => true}}}
      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", config)

      assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

      log =
        capture_log(fn ->
          expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :rpc_error, :timeout} end)
          allow(Connect, self(), channel_pid)

          ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
          assert_receive %Socket.Reply{ref: ^ref, status: :error}, 500
        end)

      assert_presence_log(log, tenant, "UnableToHandlePresence: TimeoutOnRpcCall: Node request timeout")
      assert Process.alive?(channel_pid)
    end

    # Each case makes one dependency of a presence track fail, and gives the one log line the failure writes.
    # A track failure uses a public channel. The other cases use a private channel, whose first track
    # checks the write policy.
    for {name, failing, result, line} <- [
          {"an RLS policy error", :write_authorization, {:error, :rls_policy_error, "permission denied"},
           "UnableToHandlePresence: RlsPolicyError: permission denied"},
          {"a missing partition", :write_authorization, {:error, :missing_partition},
           "UnableToHandlePresence: MissingPartition: Realtime was unable to find the expected messages partition"},
          {"an unexpected policy error", :write_authorization, {:error, %DBConnection.ConnectionError{message: "boom"}},
           "UnableToHandlePresence: UnableToSetPolicies: %DBConnection.ConnectionError{message: \"boom\", severity: :error, reason: :error}"},
          {"no write permission", :write_authorization,
           {:ok,
            %Authorization.Policies{
              broadcast: %Authorization.Policies.BroadcastPolicies{read: true},
              presence: %Authorization.Policies.PresencePolicies{read: true, write: false}
            }},
           "UnableToHandlePresence: Unauthorized: You do not have permissions to track presence on this Channel topic: test"},
          {"a database connection rate limit", :connect, {:error, :connect_rate_limit_reached},
           "UnableToHandlePresence: DatabaseConnectionRateLimitReached: Too many database connections attempts per second"},
          {"a track failure", :track, {:error, :track, :boom}, "UnableToTrackPresence: :boom"}
        ] do
      @tag :client_contract
      @tag policies: [:authenticated_all_topic_read]
      test "presence failure from #{name} replies with an empty response and logs it", %{tenant: tenant} do
        jwt = Generators.generate_jwt_token(tenant)
        {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

        private? = unquote(failing) != :track
        config = %{"config" => %{"private" => private?, "presence" => %{"enabled" => true}}}
        assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", config)
        assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

        {payload, log} =
          with_log(fn ->
            stub_presence_failure(unquote(failing), unquote(Macro.escape(result)), channel_pid)
            ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
            assert_receive %Socket.Reply{ref: ^ref, status: :error, payload: payload}, 500
            payload
          end)

        assert payload == %{}
        assert_presence_log(log, tenant, unquote(line))
        assert Process.alive?(channel_pid)
      end
    end

    for {name, key} <- [map: %{"a" => 1}, list_of_maps: [%{"a" => 1}], list: [1, 2, 3]] do
      test "presence key that is a #{name} falls back to a generated key", %{tenant: tenant} do
        jwt = Generators.generate_jwt_token(tenant)
        {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

        config = %{"config" => %{"presence" => %{"enabled" => true, "key" => unquote(Macro.escape(key))}}}

        {{:ok, _, %Socket{} = socket}, _log} = with_log(fn -> subscribe_and_join(socket, "realtime:test", config) end)

        assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

        ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
        assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500

        # Phoenix.Presence builds this diff by calling to_string/1 on the key; an untrackable key crashes the shard instead
        assert_receive %Socket.Message{topic: "realtime:test", event: "presence_diff", payload: %{joins: joins}}, 500
        assert [key] = Map.keys(joins)
        assert {:ok, _} = UUID.info(key)
      end
    end

    for {key, expected} <- [{true, "true"}, {123, "123"}] do
      test "presence key #{inspect(key)} is tracked as #{inspect(expected)}", %{tenant: tenant} do
        jwt = Generators.generate_jwt_token(tenant)
        {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

        config = %{"config" => %{"presence" => %{"enabled" => true, "key" => unquote(key)}}}
        assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", config)
        assert_receive %Socket.Message{topic: "realtime:test", event: "presence_state"}, 500

        ref = push(socket, "presence", %{"type" => "presence", "event" => "TRACK", "payload" => %{"user" => "a"}})
        assert_receive %Socket.Reply{ref: ^ref, status: :ok}, 500

        assert_receive %Socket.Message{topic: "realtime:test", event: "presence_diff", payload: %{joins: joins}}, 500
        assert Map.keys(joins) == [unquote(expected)]
      end
    end
  end

  describe "unexpected errors" do
    test "unexpected error on Connect", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Connect, :lookup_or_start_connection, fn _ ->
        {:error, "Realtime was unable to connect to the project database"}
      end)

      assert capture_log(fn ->
               assert {:error, %{reason: "Unknown Error on Channel"}} =
                        subscribe_and_join(socket, "realtime:test", %{})
             end) =~ "UnknownErrorOnChannel: Realtime was unable to connect to the project database"
    end

    @tag :client_contract
    test "unexpected error shape on Connect replies Unknown Error on Channel and logs the whole error", %{
      tenant: tenant
    } do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :unexpected, :detail} end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "Unknown Error on Channel"}} = subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "UnknownErrorOnChannel: {:error, :unexpected, :detail}"
    end

    test "an exception while failing a join does not fail the join a second time", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      test_pid = self()

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :tenant_suspended} end)

      stub(RealtimeWeb.ErrorCatalog, :lookup, fn _error ->
        send(test_pid, :lookup)
        raise "boom"
      end)

      capture_log(fn -> assert {:error, _} = subscribe_and_join(socket, "realtime:test", %{}) end)

      assert_received :lookup
      refute_received :lookup
    end

    test "an exit during join records an internal failure", %{tenant: tenant} do
      # The channel is linked to the test process
      Process.flag(:trap_exit, true)
      tenant_id = tenant.external_id
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      expect(Connect, :lookup_or_start_connection, fn _ -> exit(:timeout) end)

      capture_log(fn -> assert {:error, _} = subscribe_and_join(socket, "realtime:test", %{}) end)

      assert_receive {@request_event, ^request_ref, _,
                      %{tenant: ^tenant_id, request: :join, transport: :ws, outcome: :internal_failure, reason: :exit}}

      refute_receive {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :join}}
    end

    @tag :client_contract
    test "exception during join replies without the exception text and logs it", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Connect, :lookup_or_start_connection, fn _ -> raise "boom" end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "Unknown Error on Channel"}} = subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "UnknownErrorOnChannel: boom"
    end

    test "unexpected error while setting policies logs UnknownErrorOnChannel", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Authorization, :get_read_authorizations, fn _, _, _, _ ->
        {:error, "unexpected error"}
      end)

      assert capture_log(fn ->
               assert {:error, %{reason: "Unknown Error on Channel"}} =
                        subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
             end) =~ "UnknownErrorOnChannel: unexpected error"
    end

    test "struct error while setting policies logs UnableToSetPolicies", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      error = %DBConnection.ConnectionError{message: "unexpected error", reason: :error, severity: :error}
      expect(Authorization, :get_read_authorizations, fn _, _, _, _ -> {:error, error} end)

      assert capture_log(fn ->
               assert {:error, %{reason: "Realtime was unable to connect to the project database"}} =
                        subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
             end) =~ "UnableToSetPolicies: #{inspect(error, pretty: true)}"
    end

    test "query canceled during join logs QueryCanceled", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      error = %Postgrex.Error{postgres: %{code: :query_canceled, message: "canceling statement due to user request"}}
      expect(Authorization, :get_read_authorizations, fn _, _, _, _ -> {:error, :query_canceled, error} end)

      assert capture_log(fn ->
               assert {:error, _} =
                        subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
             end) =~ "QueryCanceled: #{inspect(error, pretty: true)}"
    end

    test "missing partition during join logs MissingPartition", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Authorization, :get_read_authorizations, fn _, _, _, _ -> {:error, :missing_partition} end)

      assert capture_log(fn ->
               assert {:error, _} =
                        subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
             end) =~ "MissingPartition: Realtime was unable to find the expected messages partition"
    end
  end

  describe "maximum number of channels per client" do
    test "logs error once when last channel slot is taken", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      Realtime.Tenants.Cache.update_cache(%{tenant | max_channels_per_client: 1})

      log =
        capture_log(fn ->
          assert {:ok, _, _} = subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "ChannelRateLimitReached: Too many channels"
    end

    @tag :client_contract
    test "does not log when channel limit is already exceeded", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      Realtime.Tenants.Cache.update_cache(%{tenant | max_channels_per_client: 1})

      # Phoenix.ChannelTest skips the transport, so set the count UserSocket.handle_in/2 would pass along
      socket = Socket.assign(socket, :channels_count, 1)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "ChannelRateLimitReached: Too many channels"}} =
                   subscribe_and_join(socket, "realtime:test2", %{})
        end)

      # capture_log also collects logs from concurrently running tests, so only look at this tenant's
      refute log |> String.split("\n") |> Enum.any?(&(&1 =~ "ChannelRateLimitReached" and &1 =~ tenant.external_id))
    end
  end

  describe "presence key size limit" do
    test "rejects a join with an oversized key and logs an error", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      limit = Application.fetch_env!(:realtime, :presence_key_max_bytes)
      key = "KEY" <> String.duplicate("x", limit)
      config = %{"config" => %{"presence" => %{"enabled" => true, "key" => key}}}

      log =
        capture_log(fn ->
          assert {:error, %{reason: "PresenceKeyTooLarge" <> _ = reason}} =
                   subscribe_and_join(socket, "realtime:test", config)

          assert reason =~ "the maximum is #{limit} bytes"
        end)

      # capture_log also collects logs from concurrently running tests, so only look at this tenant's
      lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ "PresenceKeyTooLarge" and &1 =~ tenant.external_id))
      assert length(lines) == 1
      refute log =~ key
    end

    test "does not log the oversized key when the join payload is also invalid", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      limit = Application.fetch_env!(:realtime, :presence_key_max_bytes)
      key = "KEY" <> String.duplicate("x", limit)
      config = %{"config" => %{"private" => "maybe", "presence" => %{"key" => key}}}

      log =
        capture_log(fn ->
          assert {:error, %{reason: "PresenceKeyTooLarge" <> _}} = subscribe_and_join(socket, "realtime:test", config)
        end)

      assert log |> String.split("\n") |> Enum.any?(&(&1 =~ "InvalidJoinPayload" and &1 =~ tenant.external_id))
      refute log =~ key
    end
  end

  describe "joins per socket" do
    setup %{tenant: tenant} do
      # Starts the tenant database connection so the joins below don't wait for it
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:warmup", %{})

      stub_socket_join_limit_flag(true)
      :ok
    end

    test "the bucket refills at the configured rate and holds the tenant's channel cap", %{tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | max_channels_per_client: 4})
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      interval = div(1_000_000, Application.fetch_env!(:realtime, :client_join_rate_limit)[:per_second])
      tolerance = 3 * interval

      assert %TokenBucket{interval: ^interval, tolerance: ^tolerance} = socket.private.join_bucket
    end

    test "the bucket holds at least one join when the tenant's channel cap is below 1", %{tenant: tenant} do
      Realtime.Tenants.Cache.update_cache(%{tenant | max_channels_per_client: 0})
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      assert %TokenBucket{tolerance: 0} = socket.private.join_bucket
    end

    test "rejects joins once the socket used its burst and keeps the socket connected", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 1, 2)

      assert {:ok, _, %Socket{channel_pid: channel_pid}} = subscribe_and_join(socket, "realtime:test1", %{})
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test2", %{})

      # Nothing past the bucket runs for a rejected join
      reject(&Realtime.Tenants.Cache.fetch_tenant_by_external_id/1)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "SocketJoinRateLimitReached: Too many joins on this socket"}} =
                   subscribe_and_join(socket, "realtime:test3", %{})
        end)

      assert log =~ "SocketJoinRateLimitReached: Too many joins on this socket"
      assert Process.alive?(channel_pid)
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "joins rejected for other reasons still take a token", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 1, 1)

      Realtime.Tenants.Cache.update_cache(%{tenant | private_only: true})
      capture_log(fn -> assert {:error, _} = subscribe_and_join(socket, "realtime:test1", %{}) end)
      Realtime.Tenants.Cache.update_cache(tenant)

      assert {:error, %{reason: "SocketJoinRateLimitReached: Too many joins on this socket"}} =
               subscribe_and_join(socket, "realtime:test2", %{})
    end

    test "each socket has its own bucket", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket_1} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      {:ok, %Socket{} = socket_2} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      drain_join_bucket(socket_1)

      assert {:error, %{reason: "SocketJoinRateLimitReached: " <> _}} =
               subscribe_and_join(socket_1, "realtime:test1", %{})

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket_2, "realtime:test1", %{})
    end

    test "joins are allowed again as the bucket refills", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 20, 1)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test1", %{})

      # A join can take longer than the 50ms refill interval, so take whatever refilled meanwhile
      drain_join_bucket(socket)

      assert {:error, %{reason: "SocketJoinRateLimitReached: " <> _}} =
               subscribe_and_join(socket, "realtime:test2", %{})

      Process.sleep(100)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test2", %{})
    end

    test "does not limit joins while the flag is off", %{tenant: tenant} do
      stub_socket_join_limit_flag(false)
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 1, 1)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test1", %{})
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test2", %{})
      assert :ok = TokenBucket.take(socket.private.join_bucket)
    end

    test "switching the flag off lets the next join through", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 1, 1)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test1", %{})

      assert {:error, %{reason: "SocketJoinRateLimitReached: " <> _}} =
               subscribe_and_join(socket, "realtime:test2", %{})

      stub_socket_join_limit_flag(false)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test2", %{})
    end

    test "logs every rejection", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))
      socket = put_join_bucket(socket, 1, 1)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test1", %{})

      log =
        capture_log(fn ->
          for topic <- ["realtime:test2", "realtime:test3", "realtime:test4"] do
            assert {:error, %{reason: "SocketJoinRateLimitReached: " <> _}} = subscribe_and_join(socket, topic, %{})
          end
        end)

      # Async tests log too, so only this tenant's lines count
      rejections =
        log
        |> String.split("\n")
        |> Enum.count(&(&1 =~ "SocketJoinRateLimitReached" and &1 =~ "external_id=#{tenant.external_id}"))

      assert rejections == 3
    end
  end

  @channel_error_event [:realtime, :channel, :error]
  @broadcast_limit_code "MessagePerSecondRateLimitReached"
  @broadcast_ack_config %{"broadcast" => %{"ack" => true, "self" => false}}

  describe "broadcasts per socket" do
    @describetag policies: [:authenticated_all_topic_read]

    setup %{tenant: tenant} do
      stub_socket_broadcast_limit_flag(true)
      telemetry_ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      {:ok, socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant.external_id}
    end

    test "the bucket holds the configured burst and refills at the configured rate", %{socket: socket} do
      config = Application.fetch_env!(:realtime, :client_broadcast_rate_limit)
      interval = div(1_000_000, config[:per_second])
      tolerance = (config[:burst] - 1) * interval

      assert %TokenBucket{interval: ^interval, tolerance: ^tolerance} = socket.private.broadcast_bucket
    end

    test "logs nothing for broadcasts within the bucket", context do
      %{socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      socket = put_broadcast_bucket(socket, 1, 2)
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => @broadcast_ack_config})

      for _ <- 1..2 do
        ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})
        assert_reply ref, :ok, %{}
      end

      refute_received {@channel_error_event, ^telemetry_ref, _, %{code: @broadcast_limit_code, tenant: ^tenant_id}}
    end

    test "waits for the bucket to refill and then sends a broadcast over the limit, logging nothing", context do
      %{socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      # One token every 200 ms
      socket = put_broadcast_bucket(socket, 5, 1)
      config = %{"broadcast" => %{"ack" => true, "self" => true}}
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{"n" => 1}})
      assert_reply ref, :ok, %{}
      sent_at = System.monotonic_time(:millisecond)

      log =
        capture_log(fn ->
          ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{"n" => 2}})
          assert_reply ref, :ok, %{}, 1_000
        end)

      assert System.monotonic_time(:millisecond) - sent_at >= 150
      refute log =~ @broadcast_limit_code
      assert_receive %Socket.Message{event: "broadcast", payload: %{"payload" => %{"n" => 2}}}
      refute_received {@channel_error_event, ^telemetry_ref, _, %{code: @broadcast_limit_code, tenant: ^tenant_id}}
    end

    test "holds a private broadcast over the limit before it reaches the tenant database", context do
      %{socket: socket} = context
      config = %{"private" => true, "broadcast" => %{"ack" => true}}

      assert %Socket{channel_pid: channel_pid} =
               socket = subscribe_and_join!(socket, "realtime:test", %{"config" => config})

      empty_broadcast_bucket(socket)
      test_pid = self()

      stub(Connect, :lookup_or_start_connection, fn tenant_id ->
        send(test_pid, :lookup_or_start_connection)
        Mimic.call_original(Connect, :lookup_or_start_connection, [tenant_id])
      end)

      allow(Connect, self(), channel_pid)

      ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})

      # The bucket stays empty for a minute, so the channel waits and never looks up the connection
      refute_receive :lookup_or_start_connection, 300
      refute_received %Socket.Reply{ref: ^ref}
    end

    test "all channels of a socket share its bucket", context do
      %{socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      socket = put_broadcast_bucket(socket, 10, 1)
      assert {:ok, _, socket_1} = subscribe_and_join(socket, "realtime:test1", %{"config" => @broadcast_ack_config})
      assert {:ok, _, socket_2} = subscribe_and_join(socket, "realtime:test2", %{"config" => @broadcast_ack_config})

      ref = push(socket_1, "broadcast", %{"event" => "my_event", "payload" => %{}})
      assert_reply ref, :ok, %{}
      sent_at = System.monotonic_time(:millisecond)

      # The first channel took the only token, so the second channel waits about 100 ms for the next one
      ref = push(socket_2, "broadcast", %{"event" => "my_event", "payload" => %{}})
      assert_reply ref, :ok, %{}, 1_000

      assert System.monotonic_time(:millisecond) - sent_at >= 50
      refute_received {@channel_error_event, ^telemetry_ref, _, %{code: @broadcast_limit_code, tenant: ^tenant_id}}
    end

    test "each socket has its own bucket", %{tenant: tenant} = context do
      %{socket: socket_1, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket_2} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      empty_broadcast_bucket(socket_1)

      assert {:ok, _, socket_2} = subscribe_and_join(socket_2, "realtime:test", %{"config" => @broadcast_ack_config})
      ref = push(socket_2, "broadcast", %{"event" => "my_event", "payload" => %{}})

      assert_reply ref, :ok, %{}
      refute_received {@channel_error_event, ^telemetry_ref, _, %{code: @broadcast_limit_code, tenant: ^tenant_id}}
    end

    @tag :client_contract
    test "stops the channel when more than twice the burst is queued behind an empty bucket", context do
      %{socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      # A burst of 1 allows 2 queued messages
      socket = put_broadcast_bucket(socket, 10, 1)

      assert %Socket{channel_pid: channel_pid} =
               socket = subscribe_and_join!(socket, "realtime:test", %{"config" => @broadcast_ack_config})

      # The first broadcast takes the only token, and the second finds 3 messages queued behind it
      :ok = :sys.suspend(channel_pid)
      [first_ref | _] = for _ <- 1..5, do: push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})

      log =
        capture_log(fn ->
          :ok = :sys.resume(channel_pid)

          assert_reply first_ref, :ok, %{}

          assert_receive %Socket.Message{topic: "realtime:test", event: "system", payload: payload}, 500

          assert Jason.encode!(payload) |> Jason.decode!() == %{
                   "message" => "Too many broadcasts queued on this socket",
                   "status" => "error",
                   "extension" => "system",
                   "channel" => "test"
                 }

          assert_process_down(channel_pid)
        end)

      assert log =~ "MessagePerSecondRateLimitReached: Too many broadcasts queued on this socket"
      refute log =~ "Too many broadcasts on this socket"

      assert_received {@channel_error_event, ^telemetry_ref, %{count: 1},
                       %{code: @broadcast_limit_code, tenant: ^tenant_id}}
    end

    test "records the stop of the channel as a rejected request", context do
      %{socket: socket, tenant_id: tenant_id} = context
      request_ref = :telemetry_test.attach_event_handlers(self(), [RequestMetrics.event()])
      socket = put_broadcast_bucket(socket, 10, 1)

      assert %Socket{channel_pid: channel_pid} =
               socket = subscribe_and_join!(socket, "realtime:test", %{"config" => @broadcast_ack_config})

      :ok = :sys.suspend(channel_pid)
      for _ <- 1..5, do: push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})

      capture_log(fn ->
        :ok = :sys.resume(channel_pid)
        assert_process_down(channel_pid)
      end)

      assert_received {_event, ^request_ref, _,
                       %{tenant: ^tenant_id, outcome: :rejected, reason: :message_per_second_rate_limit_reached}}
    end

    test "waits for the bucket while at most twice the burst is queued", context do
      %{socket: socket} = context
      # A burst of 1 allows 2 queued messages
      socket = put_broadcast_bucket(socket, 10, 1)

      assert %Socket{channel_pid: channel_pid} =
               socket = subscribe_and_join!(socket, "realtime:test", %{"config" => @broadcast_ack_config})

      # The first broadcast takes the only token, and the second finds 2 messages queued behind it
      :ok = :sys.suspend(channel_pid)
      refs = for _ <- 1..4, do: push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})

      capture_log(fn ->
        :ok = :sys.resume(channel_pid)
        for ref <- refs, do: assert_reply(ref, :ok, %{}, 1_000)
      end)

      refute_push "system", %{message: "Too many broadcasts queued on this socket"}
      assert Process.alive?(channel_pid)
    end

    test "logs nothing and takes no token while the flag is off", context do
      %{socket: socket, telemetry_ref: telemetry_ref, tenant_id: tenant_id} = context
      stub_socket_broadcast_limit_flag(false)
      socket = put_broadcast_bucket(socket, 1, 1)
      assert {:ok, _, socket} = subscribe_and_join(socket, "realtime:test", %{"config" => @broadcast_ack_config})

      for _ <- 1..3 do
        ref = push(socket, "broadcast", %{"event" => "my_event", "payload" => %{}})
        assert_reply ref, :ok, %{}
      end

      refute_received {@channel_error_event, ^telemetry_ref, _, %{code: @broadcast_limit_code, tenant: ^tenant_id}}
      assert TokenBucket.take(socket.private.broadcast_bucket) == :ok
    end
  end

  describe "concurrent connection counting" do
    test "a connected socket is not counted until it joins a channel", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      refute Realtime.UsersCounter.already_counted?(socket.transport_pid, tenant.external_id)
      assert Realtime.UsersCounter.tenant_users(tenant.external_id, node()) == 0

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})

      assert Realtime.UsersCounter.already_counted?(socket.transport_pid, tenant.external_id)
      assert Realtime.UsersCounter.tenant_users(tenant.external_id, node()) == 1
    end

    test "a socket that joins multiple channels is counted once", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test1", %{})
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test2", %{})
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test3", %{})

      assert Realtime.UsersCounter.tenant_users(tenant.external_id, node()) == 1
    end
  end

  describe "events rate counter" do
    test "a broadcast starts a stopped rate counter and counts", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      config = %{"broadcast" => %{"ack" => true, "self" => false}}
      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", %{"config" => config})

      RateCounterHelper.stop(tenant.external_id)

      for _ <- 1..100 do
        ref = push(socket, "broadcast", %{"event" => "message", "payload" => %{}})
        assert_reply ref, :ok, %{}
      end

      tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant)

      assert {:ok, %RateCounter{sum: 100, telemetry: %{metadata: %{tenant_region: region}}}} =
               RateCounterHelper.tick!(Tenants.events_per_second_rate(tenant_metadata))

      assert region == tenant_metadata.tenant_region
    end

    test "ensure_rate_counter starts the rate counter when it is not running", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", %{})
      rate_counter_id = Tenants.events_per_second_key(tenant)

      RateCounterHelper.stop(tenant.external_id)
      assert RateCounter.find(rate_counter_id) == {:error, :not_found}

      send(socket.channel_pid, :ensure_rate_counter)
      :sys.get_state(socket.channel_pid)

      tenant_metadata = Realtime.Telemetry.tenant_metadata(tenant)
      assert {:ok, %RateCounter{telemetry: %{metadata: metadata}}} = RateCounter.find(rate_counter_id)
      assert Map.take(metadata, [:tenant, :tenant_region]) == tenant_metadata
    end
  end

  describe "maximum number of connected clients per tenant" do
    test "not reached", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      Realtime.Tenants.Cache.update_cache(%{tenant | max_concurrent_users: 1})

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})
    end

    @tag :client_contract
    test "reached after connecting", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      Realtime.Tenants.Cache.update_cache(%{tenant | max_concurrent_users: 1})

      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      Realtime.UsersCounter.add(pid, tenant.external_id)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "ConnectionRateLimitReached: Too many connected users"}} =
                   subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "ConnectionRateLimitReached: Too many connected users"

      pid = spawn_link(fn -> Process.sleep(:infinity) end)
      Realtime.UsersCounter.add(pid, tenant.external_id)

      assert {:error, %{reason: "ConnectionRateLimitReached: Too many connected users"}} =
               subscribe_and_join(socket, "realtime:test", %{})
    end

    test "reached before connecting", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)

      Realtime.Tenants.Cache.update_cache(%{tenant | max_concurrent_users: 1})

      Realtime.UsersCounter.add(self(), tenant.external_id)

      {:error, %ClientError{reason: :too_many_connections}} =
        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
    end
  end

  @channel_error_event [:realtime, :channel, :error]

  describe "joins per tenant per node" do
    test "counts nothing for a join within the budget", %{tenant: tenant} do
      tenant = enable_node_join_budget_flag!(tenant)
      ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})

      tenant_id = tenant.external_id
      refute_receive {@channel_error_event, ^ref, _, %{code: "JoinsRateLimitReached", tenant: ^tenant_id}}
    end

    @tag :client_contract
    test "refuses a join over the budget, counts it and keeps the socket connected", %{tenant: tenant} do
      tenant = enable_node_join_budget_flag!(tenant)
      ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      use_up_node_join_budget(tenant)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "JoinsRateLimitReached: Too many joins per second"}} =
                   subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "JoinsRateLimitReached: Too many joins per second"

      tenant_id = tenant.external_id

      assert_receive {@channel_error_event, ^ref, %{count: 1},
                      %{code: "JoinsRateLimitReached", tenant: ^tenant_id, tenant_region: "us-east-1"}}

      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "refuses to connect while the budget is used up", %{tenant: tenant} do
      tenant = enable_node_join_budget_flag!(tenant)
      ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])
      jwt = Generators.generate_jwt_token(tenant)
      use_up_node_join_budget(tenant)

      assert {:error, %ClientError{reason: :too_many_node_joins}} =
               connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      # connect/3 reads the region before it checks anything, so a refused connect also has it.
      tenant_id = tenant.external_id

      assert_receive {@channel_error_event, ^ref, %{count: 1},
                      %{code: "JoinsRateLimitReached", tenant: ^tenant_id, tenant_region: "us-east-1"}}
    end

    test "connects, joins and counts nothing while the flag is off", %{tenant: tenant} do
      ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])
      jwt = Generators.generate_jwt_token(tenant)
      use_up_node_join_budget(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})

      tenant_id = tenant.external_id
      refute_receive {@channel_error_event, ^ref, _, %{code: "JoinsRateLimitReached", tenant: ^tenant_id}}
    end

    # Takes every join a minute ahead, so the bucket stays empty for the rest of the test
    defp use_up_node_join_budget(tenant) do
      future = System.monotonic_time(:microsecond) + 60_000_000
      Stream.repeatedly(fn -> Realtime.Tenants.NodeJoinBudget.take(tenant, future) end) |> Enum.find(&(&1 == :error))
    end

    # The flag is created disabled and enabled only for this tenant, so it does not leak into other tests
    defp enable_node_join_budget_flag!(tenant) do
      {:ok, flag} = Realtime.Api.upsert_feature_flag(%{name: "node_join_budget", enabled: false})
      Realtime.FeatureFlags.Cache.update_cache(flag)
      {:ok, tenant} = Realtime.FeatureFlags.set_tenant_flag("node_join_budget", tenant.external_id, true)
      Realtime.Tenants.Cache.update_cache(tenant)
      on_exit(fn -> Realtime.FeatureFlags.Cache.invalidate_cache("node_join_budget") end)
      tenant
    end
  end

  describe "Muster join" do
    test "joins the Muster scope", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Forum.Muster, :local_member?, fn _scope, _tenant_id, _pid -> false end)

      expect(Forum.Muster, :join, fn _scope, tenant_id, pid ->
        assert tenant_id == tenant.external_id
        assert pid == socket.transport_pid
        :ok
      end)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})
    end

    test "does not join again when the transport_pid is already a local member", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))

      expect(Forum.Muster, :local_member?, fn _scope, _tenant_id, _pid -> true end)
      reject(&Forum.Muster.join/3)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})
    end

    test "join fails when Muster.join raises", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      expect(Forum.Muster, :local_member?, fn _scope, _tenant_id, _pid -> false end)
      expect(Forum.Muster, :join, fn _scope, _tenant_id, _pid -> raise "boom" end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: reason}} = subscribe_and_join(socket, "realtime:test", %{})
          assert reason =~ "MusterJoinError"
        end)

      assert log =~ "MusterJoinError"
    end

    test "join fails when Muster.join exits", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      expect(Forum.Muster, :local_member?, fn _scope, _tenant_id, _pid -> false end)
      expect(Forum.Muster, :join, fn _scope, _tenant_id, _pid -> exit(:boom) end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: reason}} = subscribe_and_join(socket, "realtime:test", %{})
          assert reason =~ "MusterJoinError"
        end)

      assert log =~ "MusterJoinError"
    end

    test "join fails when Muster.join times out", %{tenant: tenant} do
      # @muster_join_await_ms (4s) is a private constant, not overridable from
      # tests, so this pays the real timeout in wall-clock time rather than
      # shrinking it.
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "error"}, conn_opts(tenant, jwt))

      expect(Forum.Muster, :local_member?, fn _scope, _tenant_id, _pid -> false end)
      expect(Forum.Muster, :join, fn _scope, _tenant_id, _pid -> Process.sleep(4_200) end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: reason}} = subscribe_and_join(socket, "realtime:test", %{})
          assert reason =~ "MusterJoinError"
          assert reason =~ "timed out"
        end)

      assert log =~ "MusterJoinError: timed out after 4000ms"
    end
  end

  describe "access_token" do
    # RS256 token with header kid "key-id-1"
    @rsa_token "eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiIsImtpZCI6ImtleS1pZC0xIn0.eyJpYXQiOjE3MTIwNDc1NjUsInJvbGUiOiJhdXRoZW50aWNhdGVkIiwic3ViIjoidXNlci1pZCIsImV4cCI6MTcxMjA1MTE2NX0.zUeoZrWK1efAc4q9y978_9qkhdXktdjf5H8O9Rw0SHcPaXW8OBcuNR2huRrgORvqFx6_sHn6nCJaWkZGzO-f8wskMD7Z4INq2JUypr6nASie3Qu2lLyeY3WTInaXNAKH-oqlfTLRskbz8zkIxOj2bBJiN9ceQLkJU-c92ndiuiG5D1jyQrGsvRdFem_cemp0yOoEaC0XWdjeV6C_UD-34GIyv3o8H4HZg1GcCiyNnAfDmLAcTOQPmqkwsRDQb-pm5O3HwpQt9WHOB6i1vzf-nmIGyCRA7STPdALK16-aiAyT4SJRxM5WN3iK8yitH7g4JETb9WocBbwIM_zfNnUI5w"

    test "shuts down with JwtSignerError when refresh token kid has no matching JWK", %{tenant: tenant} do
      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_other_kid"}]}
      {:ok, tenant} = Realtime.Api.update_tenant_by_external_id(tenant.external_id, %{jwt_jwks: jwks})
      Realtime.Tenants.Cache.update_cache(tenant)

      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = subscribe_and_join!(socket, "realtime:test", %{})

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => @rsa_token})
          assert_process_down(socket.channel_pid)
        end)

      message =
        "Failed to generate JWT signer for key ID (kid) \"key-id-1\", check your JWT secret or JWKS configuration"

      assert log =~ "JwtSignerError: #{message}"
      assert log =~ "ChannelShutdown: #{message}"
    end

    test "connects with a Vercel OIDC token issued for this tenant", %{tenant: tenant} do
      token = vercel_oidc_token(tenant, tenant.external_id)

      assert {:ok, %Socket{}} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, token))
    end

    test "refuses to connect with a Vercel OIDC token issued for another project", %{tenant: tenant} do
      token = vercel_oidc_token(tenant, "otherref")

      capture_log(fn ->
        assert {:error, %ClientError{reason: :invalid_claim}} =
                 connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, token))
      end)
    end

    test "joins with a Vercel OIDC access_token issued for this tenant", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      token = vercel_oidc_token(tenant, tenant.external_id)

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{"access_token" => token})
    end

    @tag :client_contract
    test "refuses to join with a Vercel OIDC access_token issued for another project", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      token = vercel_oidc_token(tenant, "otherref")

      log =
        capture_log(fn ->
          assert {:error, %{reason: "InvalidJWTToken: JWT claim `sub` is invalid"}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => token})
        end)

      assert log =~ "InvalidJWTToken: JWT claim `sub` is invalid"
      refute log =~ "UnknownErrorOnChannel"
    end

    test "accepts a refreshed Vercel OIDC access_token issued for this tenant", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = subscribe_and_join!(socket, "realtime:test", %{})
      token = vercel_oidc_token(tenant, tenant.external_id)

      push(socket, "access_token", %{"access_token" => token})

      assert Server.socket(socket.channel_pid).assigns.access_token == token
    end

    test "shuts down when refreshed with a Vercel OIDC access_token issued for another project", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      socket = subscribe_and_join!(socket, "realtime:test", %{})

      capture_log(fn ->
        push(socket, "access_token", %{"access_token" => vercel_oidc_token(tenant, "otherref")})
        assert_process_down(socket.channel_pid)
      end)
    end

    @tag policies: [:authenticated_all_topic_read]
    test "new valid access_token", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert socket =
               subscribe_and_join!(socket, "realtime:test", %{
                 "config" => %{"private" => true, "presence" => %{"enabled" => true}}
               })

      old_confirm_ref = socket.assigns.confirm_token_ref

      assert socket.assigns.policies == %Realtime.Tenants.Authorization.Policies{
               broadcast: %Realtime.Tenants.Authorization.Policies.BroadcastPolicies{read: true, write: nil},
               presence: %Realtime.Tenants.Authorization.Policies.PresencePolicies{read: true, write: nil}
             }

      new_token =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) + 10_000,
          role: "authenticated",
          sub: "123"
        })

      assert new_token != jwt

      push(socket, "access_token", %{"access_token" => new_token})

      socket = Server.socket(socket.channel_pid)

      assert socket.assigns.access_token == new_token
      assert socket.assigns.confirm_token_ref != old_confirm_ref
    end

    @tag policies: [:authenticated_all_topic_read]
    test "new valid access_token and policy has changed", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert socket =
               subscribe_and_join!(socket, "realtime:test", %{
                 "config" => %{"private" => true, "presence" => %{"enabled" => true}}
               })

      assert socket.assigns.policies == %Realtime.Tenants.Authorization.Policies{
               broadcast: %Realtime.Tenants.Authorization.Policies.BroadcastPolicies{read: true, write: nil},
               presence: %Realtime.Tenants.Authorization.Policies.PresencePolicies{read: true, write: nil}
             }

      new_token =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) + 10_000,
          role: "authenticated",
          sub: "123"
        })

      assert new_token != jwt

      # RLS policies removed so it should now fail
      {:ok, db_conn} = Realtime.Database.connect(tenant, "realtime_test")
      clean_table(db_conn, "realtime", "messages")

      push(socket, "access_token", %{"access_token" => new_token})

      # Channel closes
      assert_process_down(socket.channel_pid)
    end

    @tag policies: [:authenticated_all_topic_read]
    @tag :client_contract
    test "disconnects when only presence read permission is revoked on new access_token", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert socket =
               subscribe_and_join!(socket, "realtime:test", %{
                 "config" => %{"private" => true, "presence" => %{"enabled" => true}}
               })

      assert socket.assigns.policies == %Realtime.Tenants.Authorization.Policies{
               broadcast: %Realtime.Tenants.Authorization.Policies.BroadcastPolicies{read: true, write: nil},
               presence: %Realtime.Tenants.Authorization.Policies.PresencePolicies{read: true, write: nil}
             }

      new_token =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) + 10_000,
          role: "authenticated",
          sub: "123"
        })

      assert new_token != jwt

      # Replace policies so broadcast read is still allowed but presence read is revoked
      {:ok, db_conn} = Realtime.Database.connect(tenant, "realtime_test")
      clean_table(db_conn, "realtime", "messages")
      create_rls_policies(db_conn, [:authenticated_read_broadcast], %{topic: "test"})

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => new_token})

          assert_push "system", %{
            extension: "system",
            status: "error",
            message: "You no longer have permission to read from this Channel topic: test"
          }

          # Channel closes
          assert_process_down(socket.channel_pid)
        end)

      assert log =~ "ChannelShutdown: You no longer have permission to read from this Channel topic: test"
    end

    test "new valid access_token but Connect timed out", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) + 10_000,
          role: "authenticated",
          sub: "123"
        })

      assert new_token != jwt

      log =
        capture_log(fn ->
          expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :rpc_error, :timeout} end)
          allow(Connect, self(), channel_pid)

          push(socket, "access_token", %{"access_token" => new_token})

          # Channel closes
          assert_process_down(channel_pid)
        end)

      assert log =~ "ChannelShutdown: Node request timeout"
    end

    test "new valid access_token but Connect had an error", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) + 10_000,
          role: "authenticated",
          sub: "123"
        })

      assert new_token != jwt

      log =
        capture_log(fn ->
          expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :rpc_error, {:EXIT, :actual_error}} end)
          allow(Connect, self(), channel_pid)

          push(socket, "access_token", %{"access_token" => new_token})

          # Channel closes
          assert_process_down(channel_pid)
        end)

      assert log =~ "ChannelShutdown: RPC call error: {:EXIT, :actual_error}"
    end

    test "new broken access_token", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token = "not even a JWT"

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => new_token})

          # Channel closes
          assert_process_down(channel_pid)
        end)

      assert log =~ "ChannelShutdown: The token provided is not a valid JWT"

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: "The token provided is not a valid JWT",
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      # Socket also closes...
      assert_receive {:socket_close, ^channel_pid, :normal}
    end

    test "new JWT missing role claim", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token = Generators.generate_jwt_token(tenant, %{exp: System.system_time(:second) + 10_000})

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => new_token})

          # Channel closes
          assert_process_down(channel_pid)
        end)

      assert log =~ "ChannelShutdown: Fields `role` and `exp` are required in JWT"

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: "Fields `role` and `exp` are required in JWT",
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      # Socket also closes...
      assert_receive {:socket_close, ^channel_pid, :normal}
    end

    test "new JWT missing exp claim", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token = Generators.generate_jwt_token(tenant, %{role: "authenticated"})

      push(socket, "access_token", %{"access_token" => new_token})

      # Channel closes
      assert_process_down(channel_pid)

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: "Fields `role` and `exp` are required in JWT",
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      # Socket also closes...
      assert_receive {:socket_close, ^channel_pid, :normal}
    end

    test "new expired JWT", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      new_token =
        Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1000})

      push(socket, "access_token", %{"access_token" => new_token})

      # Channel closes
      assert_process_down(channel_pid)

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: message,
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      assert message =~ ~r{Token has expired \d+ seconds ago}

      # Socket also closes...
      assert_receive {:socket_close, ^channel_pid, :normal}

      assert_received {@request_event, ^request_ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :access_token,
                         transport: :ws,
                         outcome: :rejected,
                         reason: :invalid_jwt_token
                       }}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}
    end

    # The JWT check passes, then the second ticks over before confirm_token/1 compares exp to the clock
    @tag :client_contract
    test "new JWT whose exp runs out during validation", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ ->
        {:ok, %{"role" => "authenticated", "exp" => Joken.current_time()}}
      end)

      allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

      push(socket, "access_token", %{"access_token" => distinct_token(tenant, "runs-out")})

      assert_push "system", %{extension: "system", status: "error", message: message, channel: "test"}
      assert message == "Token expiration time is invalid"

      assert_process_down(channel_pid)
    end

    test "unknown error is sent as the catalog message and logs the error", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      log =
        capture_log(fn ->
          expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ -> {:error, :some_unknown_error} end)
          allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

          push(socket, "access_token", %{"access_token" => distinct_token(tenant, "unknown")})

          assert_push "system", %{extension: "system", status: "error", message: message, channel: "test"}
          assert message == "Unknown Error on Channel"
          assert_process_down(channel_pid)
        end)

      assert log =~ "UnknownErrorOnChannel: :some_unknown_error"
    end
  end

  describe "confirm token" do
    test "token with a decimal exp expires on schedule", %{tenant: tenant} do
      jwt =
        Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) + 2.25})

      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = subscribe_and_join!(socket, "realtime:test", %{})

      ref = Process.monitor(channel_pid)
      assert_receive {:DOWN, ^ref, :process, ^channel_pid, _reason}, 4000

      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: message,
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      assert message =~ ~r/^Token has expired \d+ seconds ago$/
    end

    test "token has expired", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) + 2})
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      assert %Socket{channel_pid: channel_pid} = subscribe_and_join!(socket, "realtime:test", %{})

      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      Process.sleep(2000)
      send(channel_pid, :confirm_token)

      # Channel closes
      assert_process_down(channel_pid)

      assert_receive %Socket.Message{
                       topic: "realtime:test",
                       event: "system",
                       payload: %{
                         message: "Token has expired" <> _,
                         status: "error",
                         extension: "system",
                         channel: "test"
                       }
                     },
                     1000

      # The re-check runs on a timer. It is not a client request.
      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}
    end

    test "shuts down cleanly with JwtSignerError when the signer can no longer be generated", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      %Socket{channel_pid: channel_pid} = subscribe_and_join!(socket, "realtime:test", %{})

      log =
        capture_log(fn ->
          # The periodic re-confirmation re-validates the token; simulate the JWK backing the
          # token's kid disappearing, which makes authorization fail to build a signer.
          expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ ->
            {:error, {:error_generating_signer, "key-id-1"}}
          end)

          allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

          send(channel_pid, :confirm_token)
          assert_process_down(channel_pid)
        end)

      assert log =~ "JwtSignerError"

      # A clean shutdown (not a crash) pushes a system error message and closes normally.
      assert_receive %Socket.Message{
        topic: "realtime:test",
        event: "system",
        payload: %{
          message: message,
          status: "error",
          extension: "system",
          channel: "test"
        }
      }

      assert message =~ "Failed to generate JWT signer for key ID (kid)"
      assert message =~ "key-id-1"

      assert_receive {:socket_close, ^channel_pid, :normal}
    end

    test "expired token logs ChannelShutdown", %{tenant: tenant} do
      {log, message} = recheck_error(tenant, {:error, :expired_token, "Token has expired 3 seconds ago"})

      assert message == "Token has expired 3 seconds ago"
      assert log =~ "ChannelShutdown: Token has expired 3 seconds ago"
    end

    test "missing claims", %{tenant: tenant} do
      {log, message} = recheck_error(tenant, {:error, :missing_claims})

      assert message == "Fields `role` and `exp` are required in JWT"
      assert log =~ "ChannelShutdown: Fields `role` and `exp` are required in JWT"
    end

    test "signer error without a key ID", %{tenant: tenant} do
      {log, message} = recheck_error(tenant, {:error, :error_generating_signer})

      assert message == "Failed to generate JWT signer, check your JWT secret or JWKS configuration"
      assert log =~ "JwtSignerError: Failed to generate JWT signer, check your JWT secret or JWKS configuration"
    end

    test "unknown error is sent as the catalog message", %{tenant: tenant} do
      {log, message} = recheck_error(tenant, {:error, :some_unknown_error})

      assert message == "Unknown Error on Channel"
      assert log =~ "UnknownErrorOnChannel: :some_unknown_error"
    end

    test "exp that is not in the future", %{tenant: tenant} do
      {_log, message} = recheck_error(tenant, {:ok, %{"role" => "authenticated", "exp" => Joken.current_time()}})

      assert message == "Token expiration time is invalid"
    end

    test "malformed token", %{tenant: tenant} do
      {log, message} = recheck_error(tenant, {:error, :token_malformed})

      assert message == "The token provided is not a valid JWT"
      assert log =~ "ChannelShutdown: The token provided is not a valid JWT"
    end
  end

  # Joins, makes the next token validation return `authorize_result`, fires the re-check and
  # returns the captured log and the message of the system push that closes the channel.
  defp recheck_error(tenant, authorize_result) do
    jwt = Generators.generate_jwt_token(tenant)
    {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
    %Socket{channel_pid: channel_pid} = subscribe_and_join!(socket, "realtime:test", %{})

    log =
      capture_log(fn ->
        expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ -> authorize_result end)
        allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

        send(channel_pid, :confirm_token)
        assert_process_down(channel_pid)
      end)

    assert_receive %Socket.Message{
      topic: "realtime:test",
      event: "system",
      payload: %{message: message, status: "error", extension: "system", channel: "test"}
    }

    {log, message}
  end

  describe "access_token throttling" do
    # The window is configured for the test env and only ever read, never mutated, so these stay async
    test "first refresh of a channel is applied immediately", %{tenant: tenant} do
      socket = join_public_channel(tenant)
      token = distinct_token(tenant, "first")

      push(socket, "access_token", %{"access_token" => token})

      assigns = Server.socket(socket.channel_pid).assigns
      assert assigns.access_token == token
      assert assigns.pending_access_token == nil
    end

    test "holds refreshes arriving inside the window and applies the newest when it closes", %{tenant: tenant} do
      tenant_id = tenant.external_id
      socket = join_public_channel(tenant)
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      # Consumes the free first refresh and opens the window
      first = distinct_token(tenant, "first")
      push(socket, "access_token", %{"access_token" => first})
      assert Server.socket(socket.channel_pid).assigns.access_token == first

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :access_token, transport: :ws, outcome: :success, reason: :none}}

      second = distinct_token(tenant, "second")
      third = distinct_token(tenant, "third")

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => second})
          push(socket, "access_token", %{"access_token" => third})

          # Both were coalesced into the pending slot, newest wins, and neither was verified
          assigns = Server.socket(socket.channel_pid).assigns
          assert assigns.access_token == first
          assert assigns.pending_access_token == third

          # A held refresh records nothing until it is applied
          refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}

          assert eventually(fn ->
                   assigns = Server.socket(socket.channel_pid).assigns
                   assigns.access_token == third and assigns.pending_access_token == nil
                 end)
        end)

      # Warned once for the window, not once per message
      assert log =~ "AccessTokenRefreshThrottled"
      assert log |> String.split("Token refresh throttled") |> length() == 2

      # The applied third refresh records one success. The replaced second refresh records nothing.
      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :access_token, outcome: :success, reason: :none}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}
    end

    test "a refresh that does no work records nothing", %{tenant: tenant} do
      tenant_id = tenant.external_id
      socket = join_public_channel(tenant)
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      # Consumes the free first refresh and opens the window, so the next refresh is held
      first = distinct_token(tenant, "first")
      push(socket, "access_token", %{"access_token" => first})
      assert_receive {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}

      held = distinct_token(tenant, "held")

      capture_log(fn ->
        push(socket, "access_token", %{"access_token" => held})

        # An API key, the current token, no token and the held token
        for token <- ["sb_publishable_key", first, nil, held] do
          push(socket, "access_token", %{"access_token" => token})
        end

        assert Server.socket(socket.channel_pid).assigns.pending_access_token == held
      end)

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}
    end

    test "a crash while applying a refresh records an internal failure", %{tenant: tenant} do
      # The channel is linked to the test process
      Process.flag(:trap_exit, true)
      tenant_id = tenant.external_id
      %Socket{channel_pid: channel_pid} = socket = join_public_channel(tenant)
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _token, _secret, _jwks, _tenant_id ->
        raise "boom"
      end)

      capture_log(fn ->
        push(socket, "access_token", %{"access_token" => distinct_token(tenant, "crash")})
        assert_process_down(channel_pid)
      end)

      assert_received {@request_event, ^request_ref, _,
                       %{tenant: ^tenant_id, request: :access_token, outcome: :internal_failure, reason: :error}}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: :access_token}}
    end

    test "rotating between two valid tokens costs one verification per window", %{tenant: tenant} do
      socket = join_public_channel(tenant)
      channel_pid = socket.channel_pid

      stub(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _token, _, _, _ ->
        {:ok, %{"role" => "authenticated", "exp" => System.system_time(:second) + 10_000, "sub" => "rotating"}}
      end)

      allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

      token_a = distinct_token(tenant, "a")
      token_b = distinct_token(tenant, "b")

      capture_log(fn ->
        # First refresh is free, and makes token_a the verified token
        push(socket, "access_token", %{"access_token" => token_a})
        assert Server.socket(channel_pid).assigns.access_token == token_a
        assert newly_verified_tokens() == [token_a]

        # Rotate hard: token_a matches the verified token, token_b matches the pending one,
        # so none of these reach the verifier
        for _ <- 1..25 do
          push(socket, "access_token", %{"access_token" => token_b})
          push(socket, "access_token", %{"access_token" => token_a})
        end

        assert Server.socket(channel_pid).assigns.pending_access_token == token_b
        assert newly_verified_tokens() == []

        # Exactly one more verification once the window closes
        assert eventually(fn -> Server.socket(channel_pid).assigns.access_token == token_b end)
        assert newly_verified_tokens() == [token_b]
      end)
    end

    test "held refresh is applied when the current token is about to expire", %{tenant: tenant} do
      socket = join_public_channel(tenant)
      channel_pid = socket.channel_pid
      fresh = distinct_token(tenant, "fresh")

      expired =
        Generators.generate_jwt_token(tenant, %{
          exp: System.system_time(:second) - 1,
          role: "authenticated",
          sub: "expired"
        })

      # The state the throttle produces near expiry: current token at its exp, newest refresh still
      # held. Injected rather than timed, so the window timer plays no part in the outcome.
      :sys.replace_state(channel_pid, fn socket ->
        %{socket | assigns: %{socket.assigns | access_token: expired, pending_access_token: fresh}}
      end)

      send(channel_pid, :confirm_token)

      # Queued behind :confirm_token, so this observes the state after it ran. Without the backstop
      # clause the expired token is re-verified and the channel shuts down, surfacing here as a
      # GenServer.call exit rather than a failed assertion.
      assert Server.socket(channel_pid).assigns.access_token == fresh
      assert Server.socket(channel_pid).assigns.pending_access_token == nil
      assert Process.alive?(channel_pid)
    end
  end

  describe "access_token validations" do
    @tag :client_contract
    test "access_token with an invalid signature on join", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)

      jwt =
        Generators.generate_jwt_token(random_string(), %{role: "authenticated", exp: System.system_time(:second) + 1000})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "JwtSignatureError: " <> _}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
        end)

      assert log =~ "JwtSignatureError: Failed to validate JWT signature"
    end

    @tag :client_contract
    test "no JWT signer can be built on join", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ -> {:error, :error_generating_signer} end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "JwtSignerError: " <> _}} = subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "JwtSignerError: Failed to generate JWT signer, check your JWT secret or JWKS configuration"
    end

    test "access_token has exp and iat in decimal format", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)

      jwt =
        Generators.generate_jwt_token(tenant, %{
          role: "authenticated",
          exp: System.system_time(:second) + 100.99,
          iat: System.system_time(:second) - 100.99
        })

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      assert {:ok, _, _} = subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token with a decimal exp has expired", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 10.5})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      assert {:error, %{reason: reason}} = subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
      assert reason =~ ~r/^InvalidJWTToken: Token has expired \d+ seconds ago$/
    end

    @tag :client_contract
    test "access_token has expired", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Token has expired " <> _}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token has expired log_level=warning", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1})

      assert {:ok, socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Token has expired " <> _}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token missing exp claim on join", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated"})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token missing exp claim on join log_level=warning", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{role: "authenticated"})

      assert {:ok, socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token missing role claim on join", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{exp: System.system_time(:second) + 1000})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "access_token missing role claim on join log_level=warning", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{exp: System.system_time(:second) + 1000})

      assert {:ok, socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
    end

    test "missing claims returns error no logs", %{tenant: tenant} do
      sub = random_string()
      iss = "https://#{random_string()}.com"
      exp = System.system_time(:second) + 10_000

      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{exp: exp, sub: sub, iss: iss})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
        end)

      refute log =~ "InvalidJWTToken: Fields `role` and `exp` are required in JWT"
    end

    test "missing claims returns a error with token exp, iss and sub in metadata if available log_level=warning", %{
      tenant: tenant
    } do
      sub = random_string()
      iss = "https://#{random_string()}.com"
      exp = System.system_time(:second) + 10_000

      api_key = Generators.generate_jwt_token(tenant)
      jwt = Generators.generate_jwt_token(tenant, %{exp: exp, sub: sub, iss: iss})

      assert {:ok, socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "InvalidJWTToken: Fields `role` and `exp` are required in JWT"}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
        end)

      assert log =~ "InvalidJWTToken: Fields `role` and `exp` are required in JWT"
      assert log =~ "sub=#{sub}"
      assert log =~ "iss=#{iss}"
      assert log =~ "exp=#{exp}"
    end

    test "expired jwt returns error no logs", %{tenant: tenant} do
      sub = random_string()

      api_key = Generators.generate_jwt_token(tenant)

      jwt =
        Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1, sub: sub})

      assert {:ok, socket} = connect(UserSocket, %{}, conn_opts(tenant, api_key))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "InvalidJWTToken: Token has expired " <> _}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
        end)

      refute log =~ "InvalidJWTToken: Token has expired"
    end

    test "expired jwt returns a error with sub data if available log_level=warning", %{tenant: tenant} do
      sub = random_string()

      api_key = Generators.generate_jwt_token(tenant)

      jwt =
        Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1, sub: sub})

      assert {:ok, socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "InvalidJWTToken: Token has expired " <> _}} =
                   subscribe_and_join(socket, "realtime:test", %{"access_token" => jwt})
        end)

      assert log =~ ~r/InvalidJWTToken: Token has expired \d+ seconds ago/
      assert log =~ "sub=#{sub}"
    end
  end

  describe "API Key validations" do
    test "x-api-key header has not expired", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})
    end

    test "apikey param has not expired", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)

      conn_opts = [
        connect_info: %{
          uri: URI.parse("https://#{tenant.external_id}.localhost:4000/socket/websocket"),
          x_headers: []
        }
      ]

      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning", "apikey" => api_key}, conn_opts)

      assert {:ok, _, %Socket{} = socket} = subscribe_and_join(socket, "realtime:test", %{})
      assert socket.assigns.access_token == api_key
    end

    test "join with access_token starting with sb_", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => "sb_something"})

      assert socket.assigns.access_token == api_key
    end

    test "join with user_token starting with sb_", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"user_token" => "sb_something"})

      assert socket.assigns.access_token == api_key
    end

    test "join with access_token", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      access_token = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"access_token" => access_token})

      assert socket.assigns.access_token == access_token
    end

    test "join with user_token", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant)
      user_token = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

      assert {:ok, _, %Socket{} = socket} =
               subscribe_and_join(socket, "realtime:test", %{"user_token" => user_token})

      assert socket.assigns.access_token == user_token
    end

    test "api_key with a decimal exp has expired", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 10.5})

      assert capture_log(fn ->
               assert {:error, %ClientError{reason: :expired_token}} =
                        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))
             end) =~ ~r/InvalidJWTToken: Token has expired \d+ seconds ago/
    end

    test "api_key has expired", %{tenant: tenant} do
      assert capture_log(fn ->
               api_key =
                 Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second)})

               assert {:error, %ClientError{reason: :expired_token}} =
                        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

               Process.sleep(300)
             end) =~ "InvalidJWTToken: Token has expired"

      api_key = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1})

      assert capture_log(fn ->
               assert {:error, %ClientError{reason: :expired_token}} =
                        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))
             end) =~ "InvalidJWTToken: Token has expired"
    end

    test "log_level warn, as sent by realtime-js, logs warnings", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1})

      assert capture_log(fn ->
               assert {:error, %ClientError{reason: :expired_token}} =
                        connect(UserSocket, %{"log_level" => "warn"}, conn_opts(tenant, api_key))
             end) =~ "InvalidJWTToken: Token has expired"
    end

    test "missing role claims returns a error", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant, %{exp: System.system_time(:second) + 1000})

      log =
        capture_log(fn ->
          assert {:error, %ClientError{reason: :missing_claims}} =
                   connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))
        end)

      assert log =~ "InvalidJWTToken: Fields `role` and `exp` are required in JWT"
    end

    test "missing exp claims returns a error", %{tenant: tenant} do
      api_key = Generators.generate_jwt_token(tenant, %{role: "authenticated"})

      log =
        capture_log(fn ->
          assert {:error, %ClientError{reason: :missing_claims}} =
                   connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))
        end)

      assert log =~ "InvalidJWTToken: Fields `role` and `exp` are required in JWT"
    end

    test "missing claims returns a error with token exp, iss and sub in metadata if available", %{tenant: tenant} do
      sub = random_string()
      iss = "https://#{random_string()}.com"
      exp = System.system_time(:second) + 10_000

      api_key = Generators.generate_jwt_token(tenant, %{exp: exp, sub: sub, iss: iss})

      log =
        capture_log(fn ->
          assert {:error, %ClientError{reason: :missing_claims}} =
                   connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

          Process.sleep(300)
        end)

      assert log =~ "InvalidJWTToken: Fields `role` and `exp` are required in JWT"
      assert log =~ "sub=#{sub}"
      assert log =~ "iss=#{iss}"
      assert log =~ "exp=#{exp}"
    end

    test "expired api_key returns a error with sub data if available", %{tenant: tenant} do
      sub = random_string()

      api_key =
        Generators.generate_jwt_token(tenant, %{role: "authenticated", exp: System.system_time(:second) - 1, sub: sub})

      log =
        capture_log(fn ->
          assert {:error, %ClientError{reason: :expired_token}} =
                   connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

          Process.sleep(300)
        end)

      assert log =~ "InvalidJWTToken: Token has expired"
      assert log =~ "sub=#{sub}"
    end

    test "api_key for a tenant that only has a JWKS returns an error", %{tenant: tenant} do
      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_other_kid"}]}

      {:ok, tenant} =
        Realtime.Api.update_tenant_by_external_id(tenant.external_id, %{jwt_secret: nil, jwt_jwks: jwks})

      Realtime.Tenants.Cache.update_cache(tenant)

      api_key =
        Generators.generate_jwt_token("another secret", %{
          role: "authenticated",
          exp: System.system_time(:second) + 100_000
        })

      log =
        capture_log(fn ->
          assert {:error, %ClientError{reason: :error_generating_signer}} =
                   connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, api_key))

          Process.sleep(300)
        end)

      assert log =~ "JwtSignerError"
    end
  end

  describe "tenant that only has JWKS" do
    @oct_kid "oct-key-1"
    @oct_secret "jwks-only-tenant-secret"

    setup %{tenant: tenant} do
      jwks = %{"keys" => [%{"kty" => "oct", "kid" => @oct_kid, "k" => Base.url_encode64(@oct_secret, padding: false)}]}

      {:ok, tenant} =
        Realtime.Api.update_tenant_by_external_id(tenant.external_id, %{jwt_secret: nil, jwt_jwks: jwks})

      Realtime.Tenants.Cache.update_cache(tenant)

      %{tenant: tenant}
    end

    test "connects, joins and refreshes its access_token with JWKS-signed tokens", %{tenant: tenant} do
      assert tenant.jwt_secret == nil

      {:ok, %Socket{} = socket} =
        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, oct_token("connect")))

      %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      new_token = oct_token("refresh")
      push(socket, "access_token", %{"access_token" => new_token})
      assert Server.socket(channel_pid).assigns.access_token == new_token

      # The periodic re-confirmation also verifies against the JWKS alone
      send(channel_pid, :confirm_token)
      assert Server.socket(channel_pid).assigns.access_token == new_token
      assert Process.alive?(channel_pid)
    end

    test "shuts down with JwtSignerError when refreshed with an HS256 token without kid", %{tenant: tenant} do
      {:ok, %Socket{} = socket} =
        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, oct_token("connect")))

      %Socket{channel_pid: channel_pid} = socket = subscribe_and_join!(socket, "realtime:test", %{})

      log =
        capture_log(fn ->
          push(socket, "access_token", %{"access_token" => Generators.generate_jwt_token("another secret")})
          assert_process_down(channel_pid)
        end)

      message = "Failed to generate JWT signer, check your JWT secret or JWKS configuration"
      assert log =~ "JwtSignerError: #{message}"
      assert log =~ "ChannelShutdown: #{message}"

      assert_receive %Socket.Message{
        event: "system",
        payload: %{message: "Failed to generate JWT signer, check your JWT secret or JWKS configuration"}
      }
    end

    test "shuts down with JwtSignerError when re-confirmation cannot generate a signer", %{tenant: tenant} do
      {:ok, %Socket{} = socket} =
        connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, oct_token("connect")))

      %Socket{channel_pid: channel_pid} = subscribe_and_join!(socket, "realtime:test", %{})

      log =
        capture_log(fn ->
          expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _, _, _, _ ->
            {:error, :error_generating_signer}
          end)

          allow(RealtimeWeb.ChannelsAuthorization, self(), channel_pid)

          send(channel_pid, :confirm_token)
          assert_process_down(channel_pid)
        end)

      assert log =~ "JwtSignerError"

      assert_receive %Socket.Message{
        event: "system",
        payload: %{message: "Failed to generate JWT signer, check your JWT secret or JWKS configuration"}
      }
    end
  end

  describe "checks tenant db connectivity" do
    test "successful connection proceeds with join", %{tenant: tenant} do
      tenant_id = tenant.external_id
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])
      jwt = Generators.generate_jwt_token(tenant)

      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
      assert {:ok, _, %Socket{}} = subscribe_and_join(socket, "realtime:test", %{})

      for request <- [:connect, :join] do
        assert_received {@request_event, ^request_ref, _,
                         %{tenant: ^tenant_id, request: ^request, transport: :ws, outcome: :success, reason: :none}}

        refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id, request: ^request}}
      end
    end

    @tag :client_contract
    test "suspended tenant halts join", %{tenant: tenant} do
      tenant_id = tenant.external_id
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :tenant_suspended} end)
      request_ref = :telemetry_test.attach_event_handlers(self(), [@request_event])

      log =
        capture_log(fn ->
          assert {:error, %{reason: "RealtimeDisabledForTenant: " <> _}} =
                   subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "RealtimeDisabledForTenant: Realtime disabled for this tenant"

      # Every join error records through fail_join/2, so this error stands for all of them
      assert_received {@request_event, ^request_ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :join,
                         transport: :ws,
                         outcome: :rejected,
                         reason: :realtime_disabled_for_tenant
                       }}

      refute_received {@request_event, ^request_ref, _, %{tenant: ^tenant_id}}
    end

    @tag :client_contract
    test "database connect rate limit halts join", %{tenant: tenant} do
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      expect(Connect, :lookup_or_start_connection, fn _ -> {:error, :connect_rate_limit_reached} end)

      log =
        capture_log(fn ->
          assert {:error, %{reason: "DatabaseConnectionRateLimitReached: " <> _}} =
                   subscribe_and_join(socket, "realtime:test", %{})
        end)

      assert log =~ "DatabaseConnectionRateLimitReached: Too many database connections attempts per second"
    end

    test "unsuccessful connection halts join", %{tenant: tenant} do
      extension = %{
        "type" => "postgres_cdc_rls",
        "settings" => %{
          "db_host" => "127.0.0.1",
          "db_name" => "false",
          "db_user" => "false",
          "db_password" => "false",
          "poll_interval" => 100,
          "poll_max_changes" => 100,
          "poll_max_record_bytes" => 1_048_576,
          "region" => "us-east-1",
          "ssl_enforced" => false
        }
      }

      {:ok, tenant} = update_extension(tenant, extension)
      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      log =
        capture_log(fn ->
          assert {:error, %{reason: "UnableToConnectToProject: Realtime was unable to connect to the project database"}} =
                   subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
        end)

      assert log =~ "UnableToConnectToProject: Realtime was unable to connect to the project database"
    end

    test "lack of connections halts join", %{tenant: tenant} do
      extension =
        %{
          "type" => "postgres_cdc_rls",
          "settings" => %{
            "db_host" => "127.0.0.1",
            "db_name" => "postgres",
            "db_user" => "supabase_admin",
            "db_password" => "postgres",
            "poll_interval" => 100,
            "poll_max_changes" => 100,
            "poll_max_record_bytes" => 1_048_576,
            "region" => "us-east-1",
            "ssl_enforced" => false,
            "db_pool" => 100,
            "subcriber_pool_size" => 100,
            "subs_pool_size" => 100
          }
        }

      {:ok, tenant} = update_extension(tenant, extension)

      jwt = Generators.generate_jwt_token(tenant)
      {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))

      log =
        capture_log(fn ->
          assert {:error,
                  %{reason: "DatabaseLackOfConnections: Database can't accept more connections, Realtime won't connect"}} =
                   subscribe_and_join(socket, "realtime:test", %{"config" => %{"private" => true}})
        end)

      assert log =~ "DatabaseLackOfConnections: Database can't accept more connections, Realtime won't connect"
    end
  end

  # A presence failure writes one line. The detail after the UnableToHandlePresence prefix is not logged a
  # second time, and no line gives only the bare error atom. capture_log also collects the lines of tests
  # that run at the same time, so only the lines of this test's tenant count.
  defp assert_presence_log(log, tenant, line) do
    lines = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, "external_id=#{tenant.external_id}"))
    assert Enum.any?(lines, &(&1 =~ ~r/\[\w+\] #{Regex.escape(line)}/))
    detail = String.replace_prefix(line, "UnableToHandlePresence: ", "")
    assert Enum.count(lines, &String.contains?(&1, detail)) == 1
    refute Enum.any?(lines, &String.contains?(&1, "UnableToHandlePresence: :"))
  end

  defp stub_presence_failure(:write_authorization, result, channel_pid) do
    expect(Authorization, :get_write_authorizations, fn _policies, _db_conn, _context, :presence -> result end)
    allow(Authorization, self(), channel_pid)
  end

  defp stub_presence_failure(:connect, result, channel_pid) do
    expect(Connect, :lookup_or_start_connection, fn _tenant_id -> result end)
    allow(Connect, self(), channel_pid)
  end

  defp stub_presence_failure(:track, result, channel_pid) do
    expect(Realtime.Presence, :track, fn _pid, _tenant, _topic, _key, _meta -> result end)
    allow(Realtime.Presence, self(), channel_pid)
  end

  # The tests run async, so they cannot change the configured defaults and swap in their own bucket instead
  defp put_join_bucket(%Socket{} = socket, per_second, burst) do
    %{socket | private: Map.put(socket.private, :join_bucket, TokenBucket.per_second(burst, per_second))}
  end

  defp drain_join_bucket(%Socket{private: %{join_bucket: bucket}}) do
    Stream.repeatedly(fn -> TokenBucket.take(bucket) end) |> Enum.find(&(&1 == :error))
  end

  # Twice the tenant limit, so the padding Tenants.validate_payload_size/2 allows cannot absorb it.
  # connect/3 sets the transport's max heap size on the test process. String.duplicate/2 builds the
  # data off-heap, where random_string/1 would build a list on the heap and get the test process killed.
  defp oversized_broadcast(tenant) do
    %{"event" => "my_event", "payload" => %{"data" => String.duplicate("a", tenant.max_payload_size_in_kb * 2000)}}
  end

  defp put_broadcast_bucket(%Socket{} = socket, per_second, burst) do
    %{socket | private: Map.put(socket.private, :broadcast_bucket, TokenBucket.per_second(burst, per_second))}
  end

  # Takes every token a minute ahead, so the bucket stays empty for the rest of the test
  defp empty_broadcast_bucket(%Socket{private: %{broadcast_bucket: bucket}}) do
    future = System.monotonic_time(:microsecond) + 60_000_000
    Stream.repeatedly(fn -> TokenBucket.take(bucket, future) end) |> Enum.find(&(&1 == :error))
  end

  defp stub_socket_broadcast_limit_flag(enabled) do
    stub(Realtime.FeatureFlags, :enabled?, fn
      "socket_broadcast_limit", _tenant_id -> enabled
      flag, tenant_id -> Mimic.call_original(Realtime.FeatureFlags, :enabled?, [flag, tenant_id])
    end)
  end

  defp stub_socket_join_limit_flag(enabled) do
    stub(Realtime.FeatureFlags, :enabled?, fn
      "socket_join_limit", _tenant_id -> enabled
      flag, tenant_id -> Mimic.call_original(Realtime.FeatureFlags, :enabled?, [flag, tenant_id])
    end)
  end

  defp conn_opts(tenant, token) do
    [
      connect_info: %{
        uri: URI.parse("https://#{tenant.external_id}.localhost:4000/socket/websocket"),
        x_headers: [{"x-api-key", token}]
      }
    ]
  end

  defp join_postgres_changes(tenant, connect_params \\ %{}) do
    jwt = Generators.generate_jwt_token(tenant)
    {:ok, %Socket{} = socket} = connect(UserSocket, connect_params, conn_opts(tenant, jwt))
    config = %{"postgres_changes" => [%{"event" => "INSERT", "schema" => "public"}]}

    subscribe_and_join(socket, "realtime:test", %{"config" => config})
  end

  defp join_waiting_for_postgres_changes(tenant, options, changes \\ [%{"event" => "INSERT", "schema" => "public"}]) do
    jwt = Generators.generate_jwt_token(tenant)
    {:ok, %Socket{} = socket} = connect(UserSocket, %{}, conn_opts(tenant, jwt))
    config = %{"postgres_changes" => changes, "postgres_changes_options" => options}

    subscribe_and_join(socket, "realtime:test", %{"config" => config})
  end

  defp update_extension(tenant, extension) do
    db_port = Realtime.Crypto.decrypt!(hd(tenant.extensions).settings["db_port"])

    extensions = [
      put_in(extension, ["settings", "db_port"], db_port)
    ]

    with {:ok, tenant} <- Realtime.Api.update_tenant_by_external_id(tenant.external_id, %{extensions: extensions}) do
      Realtime.Tenants.Cache.update_cache(tenant)
      {:ok, tenant}
    end
  end

  defp vercel_oidc_token(tenant, sub) do
    Generators.generate_jwt_token(tenant, %{
      iss: "https://integrations.vercel.com/oidc/oac_test",
      sub: sub,
      role: "service_role",
      exp: System.system_time(:second) + 10_000
    })
  end

  defp assert_process_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  defp join_public_channel(tenant) do
    jwt = Generators.generate_jwt_token(tenant)
    {:ok, %Socket{} = socket} = connect(UserSocket, %{"log_level" => "warning"}, conn_opts(tenant, jwt))
    subscribe_and_join!(socket, "realtime:test", %{})
  end

  # Tokens passed to the verifier since the last call, oldest first. Mimic's call log is drained by
  # reading it, so each call reports only what was verified since the previous one.
  defp newly_verified_tokens do
    RealtimeWeb.ChannelsAuthorization
    |> Mimic.calls(:authorize_conn, 4)
    |> Enum.map(fn [token | _] -> token end)
  end

  defp oct_token(sub) do
    signer = Joken.Signer.create("HS256", @oct_secret, %{"kid" => @oct_kid})
    claims = %{"role" => "authenticated", "sub" => sub, "exp" => System.system_time(:second) + 10_000}
    Joken.generate_and_sign!(%{}, claims, signer)
  end

  # The throttle only treats a token as a new refresh if it differs from the current and held ones,
  # so each one needs a distinct `sub`.
  defp distinct_token(tenant, sub) do
    Generators.generate_jwt_token(tenant, %{
      exp: System.system_time(:second) + 10_000,
      role: "authenticated",
      sub: sub
    })
  end

  defp rls_context(%{tenant: tenant, policies: policies}) do
    {:ok, conn} = Realtime.Database.connect(tenant, "realtime_test", :stop)
    create_rls_policies(conn, policies, %{topic: "realtime:test"})
    :ok
  end

  defp rls_context(_), do: :ok

  describe "handle_info {:authorize_presence_diff, msg}" do
    alias Phoenix.Socket.Broadcast
    alias RealtimeWeb.RealtimeChannel

    setup %{tenant: tenant} do
      id = {__MODULE__, tenant.external_id}

      :telemetry.attach_many(
        id,
        [[:realtime, :presence, :notify, :latency], [:realtime, :presence, :notify, :discarded]],
        &__MODULE__.handle_presence_telemetry/4,
        %{pid: self(), tenant: tenant.external_id}
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    test "pushes the diff stripped and records it over the channel path when presence.read is granted", %{
      tenant: tenant
    } do
      tenant_id = tenant.external_id
      socket = presence_socket(tenant, true)
      diff = presence_diff(%{ts: System.system_time(:millisecond) - 5, node: "elsewhere"})

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:authorize_presence_diff, diff}, socket)

      assert_receive {:socket_push, :text, json}

      assert %{"event" => "presence_diff", "payload" => %{"joins" => %{"alice" => %{"metas" => [meta]}}}} =
               Jason.decode!(json)

      assert meta["name"] == "alice"
      refute Map.has_key?(meta, "_rt")

      assert_receive {:telemetry, [:realtime, :presence, :notify, :latency], %{latency: latency},
                      %{tenant: ^tenant_id, path: :channel, origin: :remote, action: :track}}

      assert latency >= 5
      refute_receive {:telemetry, _, _, _}
    end

    test "counts the pushed diff as a presence event", %{tenant: tenant} do
      counter_key = Tenants.presence_events_per_second_key(tenant.external_id)
      Realtime.GenCounter.reset(counter_key)
      socket = presence_socket(tenant, true)
      diff = presence_diff_with(%{"alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1"}]}})

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:authorize_presence_diff, diff}, socket)

      assert Realtime.GenCounter.get(counter_key) == 1
    end

    test "drops the diff and records nothing when presence.read is denied", %{tenant: tenant} do
      socket = presence_socket(tenant, false)
      diff = presence_diff(%{ts: System.system_time(:millisecond), node: "elsewhere"})

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:authorize_presence_diff, diff}, socket)

      refute_receive {:socket_push, _, _}
      refute_receive {:telemetry, _, _, _}
    end

    test "pushes an unsampled diff and records nothing", %{tenant: tenant} do
      socket = presence_socket(tenant, true)
      diff = presence_diff_with(%{"alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1"}]}})

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:authorize_presence_diff, diff}, socket)

      assert_receive {:socket_push, :text, json}
      assert %{"event" => "presence_diff", "payload" => %{"joins" => %{"alice" => _}}} = Jason.decode!(json)
      refute_receive {:telemetry, _, _, _}
    end

    test "records one observation per stamped join, telling local from remote and track from update", %{
      tenant: tenant
    } do
      tenant_id = tenant.external_id
      socket = presence_socket(tenant, true)
      now = System.system_time(:millisecond)
      local_node = Realtime.Nodes.short_node_id_from_name(node())

      diff =
        presence_diff_with(%{
          "alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1", :_rt => %{ts: now - 2, node: local_node}}]},
          "bob" => %{
            metas: [
              %{"name" => "bob", :phx_ref => "b2", :phx_ref_prev => "b1", :_rt => %{ts: now - 800, node: "other"}}
            ]
          }
        })

      assert {:noreply, _socket} = RealtimeChannel.handle_info({:authorize_presence_diff, diff}, socket)

      assert_receive {:socket_push, :text, json}
      refute json |> IO.iodata_to_binary() |> String.contains?("_rt")

      events =
        for _ <- 1..2 do
          assert_receive {:telemetry, [:realtime, :presence, :notify, :latency], _,
                          %{tenant: ^tenant_id, path: :channel} = metadata}

          {metadata.action, metadata.origin}
        end

      assert Enum.sort(events) == [{:track, :local}, {:update, :remote}]
      refute_receive {:telemetry, _, _, _}
    end

    defp presence_socket(tenant, read?) do
      %Socket{
        joined: true,
        topic: "realtime:room",
        transport_pid: self(),
        serializer: Phoenix.Socket.V1.JSONSerializer,
        assigns: %{
          private?: true,
          tenant: tenant.external_id,
          presence_enabled?: true,
          policies: %Authorization.Policies{
            presence: %Authorization.Policies.PresencePolicies{read: read?, write: true}
          }
        }
      }
    end

    # A sampled diff as the dispatcher hands it over: the envelope is still on the meta.
    defp presence_diff(stamp) do
      presence_diff_with(%{"alice" => %{metas: [%{"name" => "alice", :phx_ref => "a1", :_rt => stamp}]}})
    end

    defp presence_diff_with(joins) do
      %Broadcast{topic: "realtime:room", event: "presence_diff", payload: %{joins: joins, leaves: %{}}}
    end
  end

  def handle_presence_telemetry(event, measurements, metadata, %{pid: pid, tenant: tenant}) do
    if metadata[:tenant] == tenant, do: send(pid, {:telemetry, event, measurements, metadata})
  end
end
