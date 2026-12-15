defmodule RealtimeWeb.UserSocketConnectErrorsTest do
  # Pins the log line of each connect error. A line is logged on one of two paths:
  #
  #   * the socket path (`RealtimeChannel.Logging`) also emits the `[:realtime, :channel, :error]` event
  #   * the plain path (`Realtime.Logs`) emits no event
  #
  # The tests assert only that connect returns an error, so they do not depend on the error's shape.
  use RealtimeWeb.ChannelCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias RealtimeWeb.UserSocket

  @channel_error_event [:realtime, :channel, :error]

  setup :set_mimic_from_context

  setup do
    tenant = tenant_fixture()
    stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:ok, tenant} end)
    telemetry_ref = :telemetry_test.attach_event_handlers(self(), [@channel_error_event])

    %{tenant: tenant, telemetry_ref: telemetry_ref}
  end

  describe "plain path" do
    test "tenant not found logs the external id", %{tenant: tenant, telemetry_ref: ref} do
      stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:error, :tenant_not_found} end)

      log = connect_log(tenant, Generators.generate_jwt_token(tenant))

      assert log =~ "TenantNotFound: Tenant not found: #{tenant.external_id}"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "missing API key", %{tenant: tenant, telemetry_ref: ref} do
      log = connect_log(tenant, nil)

      assert log =~ "MissingAPIKey: API key is missing or not a valid string"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "malformed token", %{tenant: tenant, telemetry_ref: ref} do
      log = connect_log(tenant, "not-a-jwt")

      assert log =~ "MalformedJWT: The token provided is not a valid JWT"
      refute_received {@channel_error_event, ^ref, _, _}
    end
  end

  describe "ErrorConnectingToWebsocket" do
    test "signature error", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token("another-secret-long-enough-for-hs256-signing", claims())

      assert connect_log(tenant, token) =~ "ErrorConnectingToWebsocket: {:error, :signature_error}"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "header that is not a JSON object", %{tenant: tenant, telemetry_ref: ref} do
      [_header, claims, signature] = tenant |> Generators.generate_jwt_token(claims()) |> String.split(".")
      token = Enum.join([Base.url_encode64("[]", padding: false), claims, signature], ".")

      assert connect_log(tenant, token) =~ "ErrorConnectingToWebsocket: {:error, :expected_header_map}"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "claims that are not a JSON object", %{tenant: tenant, telemetry_ref: ref} do
      [header, _claims, signature] = tenant |> Generators.generate_jwt_token(claims()) |> String.split(".")
      token = Enum.join([header, Base.url_encode64("[]", padding: false), signature], ".")

      assert connect_log(tenant, token) =~ "ErrorConnectingToWebsocket: {:error, :expected_claims_map}"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "error generating the signer", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token(tenant, claims())
      jwks = %{"keys" => [%{"kty" => "RSA", "kid" => "some_other_kid"}]}

      stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _id ->
        {:ok, %{tenant | jwt_secret: nil, jwt_jwks: jwks}}
      end)

      assert connect_log(tenant, token) =~ "ErrorConnectingToWebsocket: {:error, :error_generating_signer}"
      refute_received {@channel_error_event, ^ref, _, _}
    end

    test "an error the connect does not list", %{tenant: tenant, telemetry_ref: ref} do
      stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _external_id -> {:error, :boom} end)

      assert connect_log(tenant, Generators.generate_jwt_token(tenant)) =~
               "ErrorConnectingToWebsocket: {:error, :boom}"

      refute_received {@channel_error_event, ^ref, _, _}
    end

    # The only line of this group that the connect refactor moves, to `InvalidJWTToken` as a warning
    test "a claim that fails validation", %{tenant: tenant, telemetry_ref: ref} do
      token = Generators.generate_jwt_token(tenant, Map.put(claims(), :iat, "yesterday"))

      assert connect_log(tenant, token) =~ "ErrorConnectingToWebsocket: {:error,"
      refute_received {@channel_error_event, ^ref, _, _}
    end
  end

  describe "socket path" do
    test "tenant suspended", %{tenant: tenant, telemetry_ref: ref} do
      stub(Realtime.Tenants.Cache, :fetch_tenant_by_external_id, fn _id -> {:ok, %{tenant | suspend: true}} end)

      log = connect_log(tenant, Generators.generate_jwt_token(tenant))

      assert log =~ "RealtimeDisabledForTenant: Realtime disabled for this tenant"
      assert_received {@channel_error_event, ^ref, %{count: 1}, %{code: "RealtimeDisabledForTenant"}}
    end
  end

  defp claims, do: %{role: "authenticated", exp: System.system_time(:second) + 1000}

  defp connect_log(tenant, token) do
    capture_log(fn -> assert {:error, _} = connect(UserSocket, %{}, conn_opts(tenant, token)) end)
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
