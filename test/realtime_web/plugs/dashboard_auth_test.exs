defmodule RealtimeWeb.Plugs.DashboardAuthTest do
  # async: false - changes the :realtime app env that the plug reads
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  import Mimic
  import Generators
  import ExUnit.CaptureLog

  alias RealtimeWeb.Plugs.DashboardAuth

  # The plug runs in the test process, so private mode keeps expectations away from app processes
  setup :set_mimic_private
  setup :verify_on_exit!

  describe "basic_auth" do
    setup do
      user = random_string()
      password = random_string()

      put_env(dashboard_auth: :basic_auth, dashboard_credentials: {user, password})

      %{user: user, password: password}
    end

    test "passes the request on with the right credentials", %{user: user, password: password} do
      conn = :get |> conn("/admin/dashboard") |> using_basic_auth(user, password) |> call()

      refute conn.halted
      assert conn.status == nil
    end

    test "returns 401 and asks for credentials without an authorization header" do
      conn = :get |> conn("/admin/dashboard") |> call()

      assert conn.halted
      assert conn.status == 401
      assert get_resp_header(conn, "www-authenticate") == [~s(Basic realm="Application")]
    end

    test "returns 401 with a wrong password", %{user: user} do
      conn = :get |> conn("/admin/dashboard") |> using_basic_auth(user, "wrong") |> call()

      assert conn.halted
      assert conn.status == 401
    end

    test "returns 401 with a wrong user", %{password: password} do
      conn = :get |> conn("/admin/dashboard") |> using_basic_auth("wrong", password) |> call()

      assert conn.halted
      assert conn.status == 401
    end
  end

  describe "zta" do
    setup do
      put_env(dashboard_auth: :zta, dashboard_zta_audiences: ["dashboard-aud", "other-dashboard-aud"])
    end

    test "passes the request on with a valid token for a configured audience" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["dashboard-aud"]})) |> call()

      refute conn.halted
      assert conn.status == nil
    end

    test "accepts any configured audience" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["other-dashboard-aud"]})) |> call()

      refute conn.halted
    end

    test "accepts an audience given as a string instead of a list" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: "dashboard-aud"})) |> call()

      refute conn.halted
    end

    test "accepts a token when one of its audiences is configured" do
      authenticated_user()

      token = cf_token(%{aud: ["another-app-aud", "dashboard-aud"]})
      conn = :get |> conn("/admin/dashboard") |> using_cf_token(token) |> call()

      refute conn.halted
    end

    test "authenticates with the Realtime.ZTA server" do
      expect(NimbleZTA.Cloudflare, :authenticate, fn name, conn ->
        assert name == Realtime.ZTA
        {conn, %{email: "user@example.com"}}
      end)

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["dashboard-aud"]})) |> call()

      refute conn.halted
    end

    test "returns 403 when NimbleZTA finds no user" do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, nil} end)

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["dashboard-aud"]})) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 for a token issued for another Access application" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["another-app-aud"]})) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 for an expired token" do
      authenticated_user()

      token = cf_token(%{aud: ["dashboard-aud"], exp: System.os_time(:second) - 1})
      conn = :get |> conn("/admin/dashboard") |> using_cf_token(token) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 for a token without exp" do
      authenticated_user()

      token = generate_jwt_token(random_string(), %{aud: ["dashboard-aud"]})
      conn = :get |> conn("/admin/dashboard") |> using_cf_token(token) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 for a token whose exp is not an integer" do
      authenticated_user()

      token = cf_token(%{aud: ["dashboard-aud"], exp: "#{System.os_time(:second) + 60}"})
      conn = :get |> conn("/admin/dashboard") |> using_cf_token(token) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 for a token without aud" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{})) |> call()

      assert_forbidden(conn)
    end

    test "returns 403 when the header is not a JWT" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> using_cf_token("not-a-jwt") |> call()

      assert_forbidden(conn)
    end

    test "returns 403 when NimbleZTA returns a user but the request has no token header" do
      authenticated_user()

      conn = :get |> conn("/admin/dashboard") |> call()

      assert_forbidden(conn)
    end

    test "returns 403 when the request has more than one token header" do
      authenticated_user()

      token = cf_token(%{aud: ["dashboard-aud"]})

      conn =
        :get
        |> conn("/admin/dashboard")
        |> Map.update!(:req_headers, &([{"cf-access-jwt-assertion", token}, {"cf-access-jwt-assertion", token}] ++ &1))
        |> call()

      assert_forbidden(conn)
    end

    test "returns 503 and logs the reason when the ZTA server is unavailable" do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, _conn -> exit(:noproc) end)

      log =
        capture_log(fn ->
          conn = :get |> conn("/admin/dashboard") |> using_cf_token(cf_token(%{aud: ["dashboard-aud"]})) |> call()

          assert conn.halted
          assert conn.status == 503
        end)

      assert log =~ "ZTA authentication failed: :noproc"
    end
  end

  defp call(conn), do: DashboardAuth.call(conn, DashboardAuth.init([]))

  defp put_env(env) do
    for {key, value} <- env do
      Application.put_env(:realtime, key, value)
      on_exit(fn -> Application.delete_env(:realtime, key) end)
    end

    :ok
  end

  defp authenticated_user do
    expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, %{email: "user@example.com"}} end)
  end

  defp assert_forbidden(conn) do
    assert conn.halted
    assert conn.status == 403
  end

  defp cf_token(claims) do
    generate_jwt_token(random_string(), Map.merge(%{exp: System.os_time(:second) + 60}, claims))
  end

  defp using_cf_token(conn, token), do: put_req_header(conn, "cf-access-jwt-assertion", token)

  defp using_basic_auth(conn, username, password) do
    put_req_header(conn, "authorization", "Basic " <> Base.encode64("#{username}:#{password}"))
  end
end
