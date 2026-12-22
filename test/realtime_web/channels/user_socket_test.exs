defmodule RealtimeWeb.UserSocketTest do
  use ExUnit.Case, async: true
  use Mimic
  import ExUnit.CaptureLog
  import Plug.Test

  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.Socket.V2Serializer
  alias RealtimeWeb.UserSocket

  @socket %Phoenix.Socket{
    serializer: V2Serializer,
    assigns: %{
      tenant: "test-tenant",
      tenant_region: "us-east-1",
      access_token: "test-token",
      log_level: :error,
      channels_count: 0
    }
  }
  @state {%{channels: %{}, channels_inverse: %{}, max_parse_heap_size: 4_000_000}, @socket}

  describe "disconnect/1" do
    test "returns :ok" do
      assert :ok = UserSocket.disconnect("tenant-disconnect-ok")
    end

    test "broadcasts socket drain to subscribers topic" do
      tenant_id = "tenant-disconnect-drain"
      Phoenix.PubSub.subscribe(Realtime.PubSub, UserSocket.subscribers_id(tenant_id))

      UserSocket.disconnect(tenant_id)

      assert_receive :socket_drain
    end

    test "broadcasts system disconnect message to operations topic" do
      tenant_id = "tenant-disconnect-ops"
      Phoenix.PubSub.subscribe(Realtime.PubSub, "realtime:operations:" <> tenant_id)

      UserSocket.disconnect(tenant_id)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "system",
        payload: %{extension: "system", status: "ok", message: "Server requested disconnect"}
      }
    end

    test "logs a warning with tenant id" do
      tenant_id = "tenant-disconnect-log"

      log =
        capture_log(fn ->
          UserSocket.disconnect(tenant_id)
        end)

      assert log =~ "Disconnecting all sockets for tenant #{tenant_id}"
    end
  end

  describe "kill_local/1" do
    test "kills the tenant's sockets and logs how many" do
      tenant_id = "tenant-kill-local"
      sockets = for _ <- 1..2, do: socket_subscriber(tenant_id)
      other = socket_subscriber("tenant-kill-local-other")
      refs = for pid <- sockets, do: {Process.monitor(pid), pid}

      log = capture_log(fn -> assert :ok = UserSocket.kill_local(tenant_id) end)

      for {ref, pid} <- refs, do: assert_receive({:DOWN, ^ref, :process, ^pid, :killed})
      assert Process.alive?(other)
      assert log =~ "Killing 2 sockets still connected for tenant #{tenant_id}"
    end

    test "does not log without sockets" do
      log = capture_log(fn -> assert :ok = UserSocket.kill_local("tenant-kill-local-none") end)
      refute log =~ "Killing"
    end
  end

  describe "disconnect_and_kill/1" do
    test "drains the tenant's sockets, then kills them once the configured delay is over" do
      tenant_id = "tenant-disconnect-and-kill"
      socket = socket_subscriber(tenant_id)
      ref = Process.monitor(socket)
      Phoenix.PubSub.subscribe(Realtime.PubSub, "realtime:operations:" <> tenant_id)

      log = capture_log(fn -> assert :ok = UserSocket.disconnect_and_kill(tenant_id) end)

      assert log =~ "Disconnecting all sockets for tenant #{tenant_id}"
      assert_receive %Phoenix.Socket.Broadcast{event: "system", payload: %{message: "Server requested disconnect"}}
      assert_receive {:socket_received, ^socket, :socket_drain}
      refute_receive {:DOWN, ^ref, :process, ^socket, _}, 100
      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}, 1000
    end
  end

  describe "disconnect_and_kill_local/2" do
    test "drains the tenant's sockets on this node, then kills them after the given delay" do
      tenant_id = "tenant-disconnect-and-kill-local"
      socket = socket_subscriber(tenant_id)
      other = socket_subscriber("tenant-disconnect-and-kill-local-other")
      ref = Process.monitor(socket)
      Phoenix.PubSub.subscribe(Realtime.PubSub, "realtime:operations:" <> tenant_id)

      assert :ok = UserSocket.disconnect_and_kill_local(tenant_id, 50)

      assert_receive %Phoenix.Socket.Broadcast{event: "system", payload: %{message: "Server requested disconnect"}}
      assert_receive {:socket_received, ^socket, :socket_drain}
      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}, 1000
      refute_received {:socket_received, ^other, _}
      assert Process.alive?(other)
    end
  end

  # Stands in for a socket transport, which subscribes to its socket id on init. Forwards what it receives, like a
  # transport that never acts on the drain.
  defp socket_subscriber(tenant_id) do
    test_pid = self()

    pid =
      spawn(fn ->
        Phoenix.PubSub.subscribe(Realtime.PubSub, UserSocket.subscribers_id(tenant_id))
        send(test_pid, :subscribed)
        forward_received(test_pid)
      end)

    assert_receive :subscribed
    pid
  end

  defp forward_received(test_pid) do
    receive do
      msg -> send(test_pid, {:socket_received, self(), msg})
    end

    forward_received(test_pid)
  end

  describe "handle_in/2 with invalid messages" do
    test "does not crash and logs when message is an array with not enough items" do
      raw = Jason.encode!(["join_ref", "ref", "topic"])

      log =
        capture_log(fn ->
          assert {:ok, @state} = UserSocket.handle_in({raw, [opcode: :text]}, @state)
        end)

      assert log =~ "MalformedWebSocketMessage"
    end

    test "does not crash and logs when message is a map" do
      raw = Jason.encode!(%{"topic" => "t", "event" => "e", "payload" => %{}})

      log =
        capture_log(fn ->
          assert {:ok, @state} = UserSocket.handle_in({raw, [opcode: :text]}, @state)
        end)

      assert log =~ "MalformedWebSocketMessage"
    end

    test "does not crash and logs when message is empty string" do
      log =
        capture_log(fn ->
          assert {:ok, @state} = UserSocket.handle_in({"", [opcode: :text]}, @state)
        end)

      assert log =~ "MalformedWebSocketMessage"
    end

    test "does not crash and logs when message is invalid JSON" do
      log =
        capture_log(fn ->
          assert {:ok, @state} = UserSocket.handle_in({"not json", [opcode: :text]}, @state)
        end)

      assert log =~ "MalformedWebSocketMessage"
    end

    test "does not crash and logs on unexpected errors" do
      log =
        capture_log(fn ->
          assert {:ok, @state} = UserSocket.handle_in({:not_a_binary, [opcode: :text]}, @state)
        end)

      assert log =~ "UnknownErrorOnWebSocketMessage"
    end
  end

  describe "handle_info/2 with :measure_traffic" do
    setup do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:realtime, :channel, :output_bytes],
          [:realtime, :channel, :input_bytes]
        ])

      # A transport process with no port links reports zero stats
      transport_pid = spawn_link(fn -> Process.sleep(:infinity) end)
      {channels_state, socket} = @state

      %{ref: ref, state: {channels_state, %{socket | transport_pid: transport_pid}}}
    end

    test "fires no telemetry when transport_pid is nil", %{ref: ref} do
      assert {:ok, @state} = UserSocket.handle_info({:measure_traffic, 42, 99}, @state)

      refute_received {[:realtime, :channel, _], ^ref, _, %{tenant: "test-tenant"}}
    end

    test "fires output_bytes and input_bytes telemetry with the tenant", %{ref: ref, state: state} do
      assert {:ok, ^state} = UserSocket.handle_info({:measure_traffic, 0, 0}, state)

      metadata = %{tenant: "test-tenant", tenant_region: "us-east-1"}
      assert_received {[:realtime, :channel, :output_bytes], ^ref, %{size: 0}, ^metadata}
      assert_received {[:realtime, :channel, :input_bytes], ^ref, %{size: 0}, ^metadata}
    end

    test "clamps deltas to zero when the previous stats exceed the current ones", %{ref: ref, state: state} do
      assert {:ok, ^state} = UserSocket.handle_info({:measure_traffic, 1000, 500}, state)

      metadata = %{tenant: "test-tenant", tenant_region: "us-east-1"}
      assert_received {[:realtime, :channel, :output_bytes], ^ref, %{size: 0}, ^metadata}
      assert_received {[:realtime, :channel, :input_bytes], ^ref, %{size: 0}, ^metadata}
    end
  end

  describe "init/1 max heap size" do
    test "does not count shared binaries when websocket_heap_shared_binaries is off" do
      stub_heap_shared_binaries_flag(false)

      assert {:ok, _state} = UserSocket.init(@state)

      assert {:max_heap_size, %{size: size, kill: true, include_shared_binaries: false}} =
               Process.info(self(), :max_heap_size)

      assert size == :persistent_term.get({UserSocket, :websocket_max_heap_size})
    end

    test "counts shared binaries when websocket_heap_shared_binaries is on" do
      stub_heap_shared_binaries_flag(true)

      assert {:ok, _state} = UserSocket.init(@state)

      assert {:max_heap_size, %{size: size, kill: true, error_logger: true, include_shared_binaries: true}} =
               Process.info(self(), :max_heap_size)

      assert size == :persistent_term.get({UserSocket, :websocket_max_heap_size})
    end
  end

  describe "init/1 fullsweep_after" do
    test "sets the configured fullsweep_after on the transport process" do
      assert {:ok, _state} = UserSocket.init(@state)

      assert Process.info(self(), :fullsweep_after) ==
               {:fullsweep_after, :persistent_term.get({UserSocket, :websocket_fullsweep_after})}
    end
  end

  describe "init/1 max parse heap size" do
    setup do
      stub_heap_shared_binaries_flag(false)
      :ok
    end

    test "decodes with the same heap limit as the socket process" do
      assert {:ok, {%{max_parse_heap_size: size}, _socket}} = UserSocket.init(@state)
      assert size == :persistent_term.get({UserSocket, :websocket_max_heap_size})
    end
  end

  describe "no channels timer" do
    test "closes a socket without channels when its timer fires" do
      timer = make_ref()

      state =
        {%{channels: %{}, channels_inverse: %{}, max_parse_heap_size: 4_000_000},
         %{@socket | private: %{no_channels_timer: timer}}}

      assert {:stop, {:shutdown, :no_channels}, {1001, "No channels joined"}, ^state} =
               UserSocket.handle_info({:timeout, timer, :no_channels}, state)
    end

    test "ignores a timer that has since been replaced" do
      # Restarting the timer cancels the previous one asynchronously, so its message can still arrive
      state =
        {%{channels: %{}, channels_inverse: %{}, max_parse_heap_size: 4_000_000},
         %{@socket | private: %{no_channels_timer: make_ref()}}}

      assert {:ok, ^state} = UserSocket.handle_info({:timeout, make_ref(), :no_channels}, state)
    end

    test "clears the timer when it fires while channels are open" do
      timer = make_ref()
      channels = %{"realtime:topic" => {self(), make_ref(), :joined}}

      state =
        {%{channels: channels, channels_inverse: %{}, max_parse_heap_size: 4_000_000},
         %{@socket | private: %{no_channels_timer: timer}}}

      assert {:ok, {%{channels: ^channels}, %{private: %{no_channels_timer: nil}}}} =
               UserSocket.handle_info({:timeout, timer, :no_channels}, state)
    end

    test "keeps the timer running when a join is rejected on a socket without channels" do
      socket = %{@socket | handler: UserSocket, private: %{no_channels_timer: make_ref()}}
      state = {%{channels: %{}, channels_inverse: %{}, max_parse_heap_size: 4_000_000}, socket}
      # A topic without a channel is rejected by Phoenix without starting one
      raw = Jason.encode!(["1", "1", "unknown:topic", "phx_join", %{}])

      assert {:reply, :error, _reply, ^state} = UserSocket.handle_in({raw, [opcode: :text]}, state)
    end
  end

  describe "channels count" do
    test "passes the number of open channels along before Phoenix handles a message" do
      channels = %{
        "realtime:a" => {self(), make_ref(), :joined},
        "realtime:b" => {self(), make_ref(), :leaving}
      }

      state =
        {%{channels: channels, channels_inverse: %{}, max_parse_heap_size: 4_000_000}, %{@socket | handler: UserSocket}}

      raw = Jason.encode!([nil, "1", "phoenix", "heartbeat", %{}])

      assert {:reply, :ok, _reply, {_, %{assigns: %{channels_count: 2}}}} =
               UserSocket.handle_in({raw, [opcode: :text]}, state)
    end
  end

  describe "handle_error/2" do
    for {reason, error, status, message} <- [
          {:missing_api_key, {:error, :missing_api_key}, 401, "API key is missing"},
          {:expired_token, {:error, :expired_token, "Token has expired 5 seconds ago"}, 401, "Token has expired"},
          {:missing_claims, {:error, :missing_claims}, 401, "Fields `role` and `exp` are required in JWT"},
          {:token_malformed, {:error, :token_malformed}, 401, "The token provided is not a valid JWT"},
          {:invalid_token, {:error, :invalid_token}, 401, "The token provided is not a valid JWT"},
          {:signature_error, {:error, :signature_error}, 401, "Failed to validate JWT signature"},
          {:error_generating_signer, {:error, :error_generating_signer}, 401,
           "Failed to generate JWT signer, check your JWT secret or JWKS configuration"},
          {:tenant_suspended, {:error, :tenant_suspended}, 403, "Realtime was disabled for this tenant"},
          {:tenant_not_found, {:error, :tenant_not_found}, 404, "Tenant not found"},
          {:too_many_connections, {:error, :too_many_connections}, 429, "Too many connected users"},
          {:too_many_node_joins, {:error, :too_many_node_joins}, 429, "Too many joins per second"}
        ] do
      @tag :client_contract
      test "maps #{reason} to a #{status} JSON response" do
        conn =
          UserSocket.handle_error(conn(:get, "/socket/websocket"), ErrorCatalog.lookup(unquote(Macro.escape(error))))

        assert conn.status == unquote(status)
        assert Jason.decode!(conn.resp_body) == %{"error" => unquote(message)}

        assert Plug.Conn.get_resp_header(conn, "content-type") == [
                 "application/json; charset=utf-8"
               ]
      end
    end

    test "display kid on bad signer error" do
      conn =
        UserSocket.handle_error(
          conn(:get, "/socket/websocket"),
          ErrorCatalog.lookup({:error, {:error_generating_signer, "19de8c2c"}})
        )

      assert conn.status == 401

      assert Jason.decode!(conn.resp_body) ==
               %{
                 "error" =>
                   "Failed to generate JWT signer for key ID (kid) \"19de8c2c\", check your JWT secret or JWKS configuration"
               }
    end

    test "maps a JWT claim that fails validation to a 401 JSON response" do
      secret = "user-socket-test-secret-long-enough-for-hs256"
      exp = System.system_time(:second) + 1000
      jwt = Generators.generate_jwt_token(secret, %{role: "authenticated", exp: exp, iat: "yesterday"})
      error = RealtimeWeb.ChannelsAuthorization.authorize_conn(jwt, secret, nil, "tenant")

      conn = UserSocket.handle_error(conn(:get, "/socket/websocket"), ErrorCatalog.lookup(error))

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "JWT claim `iat` is invalid"}
    end

    test "maps a JWT header that is not a JSON object to a 401 JSON response" do
      secret = "user-socket-test-secret-long-enough-for-hs256"
      jwt = Generators.generate_jwt_token(secret, %{role: "authenticated", exp: System.system_time(:second) + 1000})
      [_header, claims, signature] = String.split(jwt, ".")
      jwt = Enum.join([Base.url_encode64("[]", padding: false), claims, signature], ".")
      error = RealtimeWeb.ChannelsAuthorization.authorize_conn(jwt, secret, nil, "tenant")

      conn = UserSocket.handle_error(conn(:get, "/socket/websocket"), ErrorCatalog.lookup(error))

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body) == %{"error" => "The token provided is not a valid JWT"}
    end

    test "maps unknown reasons to a generic 500 JSON response" do
      conn = UserSocket.handle_error(conn(:get, "/socket/websocket"), ErrorCatalog.lookup({:error, :some_weird_reason}))

      assert conn.status == 500
      assert Jason.decode!(conn.resp_body) == %{"error" => "Error connecting to Realtime"}
    end
  end

  defp stub_heap_shared_binaries_flag(enabled) do
    stub(Realtime.FeatureFlags, :enabled?, fn
      "websocket_heap_shared_binaries", "test-tenant" -> enabled
      flag, tenant_id -> Mimic.call_original(Realtime.FeatureFlags, :enabled?, [flag, tenant_id])
    end)
  end
end
