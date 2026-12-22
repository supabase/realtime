defmodule RealtimeWeb.UserSocketConnectErrorsTest do
  # Pins the log line of each connect error, the `[:realtime, :channel, :error]` event that an error-level
  # line emits, and the client request outcome of a connect.
  #
  # The tests assert only that connect returns an error, so they do not depend on the error's shape.
  use RealtimeWeb.ChannelCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias RealtimeWeb.RequestMetrics
  alias RealtimeWeb.UserSocket

  @channel_error_event [:realtime, :channel, :error]
  @request_event RequestMetrics.event()

  setup :set_mimic_from_context
  setup :verify_on_exit!

  setup do
    tenant = tenant_fixture()
    stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:ok, tenant} end)
    telemetry_ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event, @request_event])

    %{tenant: tenant, telemetry_ref: telemetry_ref}
  end

  describe "request outcome" do
    test "a crash in connect records an internal failure and raises", %{tenant: tenant, telemetry_ref: ref} do
      tenant_id = tenant.external_id

      expect(RealtimeWeb.ChannelsAuthorization, :authorize_conn, fn _token, _secret, _jwks, _tenant_id ->
        raise "boom"
      end)

      assert_raise RuntimeError, "boom", fn ->
        connect(UserSocket, %{}, conn_opts(tenant, Generators.generate_jwt_token(tenant)))
      end

      assert_received {@request_event, ^ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :connect,
                         transport: :ws,
                         outcome: :internal_failure,
                         reason: :error
                       }}

      refute_received {@request_event, ^ref, _, %{tenant: ^tenant_id}}
    end
  end

  describe "own log line" do
    test "tenant not found logs the external id", %{tenant: tenant, telemetry_ref: ref} do
      expect(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:error, :tenant_not_found} end)

      log = connect_log(tenant, Generators.generate_jwt_token(tenant))

      assert log =~ "TenantNotFound: Tenant not found: #{tenant.external_id}"
      assert_error_event(ref, tenant, "TenantNotFound")
    end

    test "missing API key", %{tenant: tenant, telemetry_ref: ref} do
      tenant_id = tenant.external_id
      log = connect_log(tenant, nil)

      assert log =~ "MissingAPIKey: API key is missing or not a valid string"
      assert_error_event(ref, tenant, "MissingAPIKey")

      # Every connect error records through the same path, so this error stands for all of them
      assert_received {@request_event, ^ref, _,
                       %{
                         tenant: ^tenant_id,
                         request: :connect,
                         transport: :ws,
                         outcome: :rejected,
                         reason: :missing_api_key
                       }}

      refute_received {@request_event, ^ref, _, %{tenant: ^tenant_id}}
    end

    test "malformed token", %{tenant: tenant, telemetry_ref: ref} do
      log = connect_log(tenant, "not-a-jwt")

      assert log =~ "MalformedJWT: The token provided is not a valid JWT"
      assert_error_event(ref, tenant, "MalformedJWT")
    end

    test "a claim that fails validation", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token(tenant, Map.put(claims(), :iat, "yesterday"))

      log = connect_log(tenant, token, %{"log_level" => "warning"})

      assert log =~ "InvalidJWTToken: JWT claim `iat` is invalid"
      # Only an error-level line emits the event
      refute_error_event(ref, tenant)
    end
  end

  describe "token that the verifier refuses" do
    test "signature error", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token("another-secret-long-enough-for-hs256-signing", claims())

      assert connect_log(tenant, token) =~ "JwtSignatureError: Failed to validate JWT signature"
      assert_error_event(ref, tenant, "JwtSignatureError")
    end

    test "header that is not a JSON object", %{tenant: tenant, telemetry_ref: ref} do
      [_header, claims, signature] = tenant |> Generators.generate_jwt_token(claims()) |> String.split(".")
      token = Enum.join([Base.url_encode64("[]", padding: false), claims, signature], ".")

      assert connect_log(tenant, token) =~ "MalformedJWT: The token provided is not a valid JWT"
      assert_error_event(ref, tenant, "MalformedJWT")
    end

    test "claims that are not a JSON object", %{tenant: tenant, telemetry_ref: ref} do
      [header, _claims, signature] = tenant |> Generators.generate_jwt_token(claims()) |> String.split(".")
      token = Enum.join([header, Base.url_encode64("[]", padding: false), signature], ".")

      assert connect_log(tenant, token) =~ "MalformedJWT: The token provided is not a valid JWT"
      assert_error_event(ref, tenant, "MalformedJWT")
    end

    test "error generating the signer", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token(tenant, claims())
      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_other_kid"}]}

      expect(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _id ->
        {:ok, %{tenant | jwt_secret: nil, jwt_jwks: jwks}}
      end)

      assert connect_log(tenant, token) =~
               "JwtSignerError: Failed to generate JWT signer, check your JWT secret or JWKS configuration"

      assert_error_event(ref, tenant, "JwtSignerError")
    end

    test "an error the catalog does not list", %{tenant: tenant, telemetry_ref: ref} do
      expect(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:error, :boom} end)

      assert connect_log(tenant, Generators.generate_jwt_token(tenant)) =~
               "ErrorConnectingToWebsocket: {:error, :boom}"

      assert_error_event(ref, tenant, "ErrorConnectingToWebsocket")
    end
  end

  describe "tenant suspended" do
    test "logs and emits the event", %{tenant: tenant, telemetry_ref: ref} do
      expect(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _id -> {:ok, %{tenant | suspend: true}} end)

      log = connect_log(tenant, Generators.generate_jwt_token(tenant))

      assert log =~ "RealtimeDisabledForTenant: Realtime disabled for this tenant"
      assert_error_event(ref, tenant, "RealtimeDisabledForTenant")
    end
  end

  # The event handlers are global, so the mailbox also gets the events of other tests
  defp assert_error_event(ref, tenant, code) do
    external_id = tenant.external_id
    assert_received {@channel_error_event, ^ref, %{count: 1}, %{code: ^code, tenant: ^external_id}}
  end

  defp refute_error_event(ref, tenant) do
    external_id = tenant.external_id
    refute_received {@channel_error_event, ^ref, _, %{tenant: ^external_id}}
  end

  defp claims, do: %{role: "authenticated", exp: System.system_time(:second) + 1000}

  defp connect_log(tenant, token, params \\ %{}) do
    capture_log(fn -> assert {:error, _} = connect(UserSocket, params, conn_opts(tenant, token)) end)
  end

  defp conn_opts(tenant, token) do
    [
      connect_info: %{
        uri: URI.parse("https://#{tenant.external_id}.localhost:4000/socket/websocket"),
        x_headers: [{"x-api-key", token}]
      }
    ]
  end
end
