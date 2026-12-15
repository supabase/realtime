defmodule RealtimeWeb.LiveDashboardTest do
  use RealtimeWeb.ConnCase
  import Generators
  import Mimic

  setup :set_mimic_from_context
  setup :verify_on_exit!

  describe "live_dashboard with basic_auth" do
    setup do
      user = random_string()
      password = random_string()

      Application.put_env(:realtime, :dashboard_auth, :basic_auth)
      Application.put_env(:realtime, :dashboard_credentials, {user, password})

      on_exit(fn ->
        Application.delete_env(:realtime, :dashboard_auth)
        Application.delete_env(:realtime, :dashboard_credentials)
      end)

      %{user: user, password: password}
    end

    test "with credentials renders view", %{conn: conn, user: user, password: password} do
      path =
        conn
        |> using_basic_auth(user, password)
        |> get("/admin/dashboard")
        |> redirected_to(302)

      conn = conn |> recycle() |> using_basic_auth(user, password) |> get(path)

      assert html_response(conn, 200) =~ "Dashboard"
    end

    test "without credentials returns 401", %{conn: conn} do
      assert conn |> get("/admin/dashboard") |> response(401)
    end

    test "with wrong credentials returns 401", %{conn: conn} do
      assert conn |> using_basic_auth("wrong", "wrong") |> get("/admin/dashboard") |> response(401)
    end
  end

  describe "live_dashboard with zta" do
    setup do
      Application.put_env(:realtime, :dashboard_auth, :zta)
      Application.put_env(:realtime, :dashboard_zta_audiences, ["dashboard-aud", "other-dashboard-aud"])

      on_exit(fn ->
        Application.delete_env(:realtime, :dashboard_auth)
        Application.delete_env(:realtime, :dashboard_zta_audiences)
      end)
    end

    test "with valid cf token renders view", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, 2, fn _name, conn -> {conn, %{email: "user@example.com"}} end)
      token = cf_token(%{aud: ["dashboard-aud"]})

      path = conn |> using_cf_token(token) |> get("/admin/dashboard") |> redirected_to(302)
      conn = conn |> recycle() |> using_cf_token(token) |> get(path)

      assert html_response(conn, 200) =~ "Dashboard"
    end

    test "accepts any configured audience", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, %{email: "user@example.com"}} end)

      assert conn |> using_cf_token(cf_token(%{aud: "other-dashboard-aud"})) |> get("/admin/dashboard") |> response(302)
    end

    test "with a cf token for another application returns 403", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, %{email: "user@example.com"}} end)

      assert conn |> using_cf_token(cf_token(%{aud: ["another-app-aud"]})) |> get("/admin/dashboard") |> response(403)
    end

    test "with an expired cf token returns 403", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, %{email: "user@example.com"}} end)
      token = cf_token(%{aud: ["dashboard-aud"], exp: System.os_time(:second) - 1})

      assert conn |> using_cf_token(token) |> get("/admin/dashboard") |> response(403)
    end

    test "without cf token returns 403", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, conn -> {conn, nil} end)

      assert conn |> get("/admin/dashboard") |> response(403)
    end

    test "when zta service is unavailable returns 503", %{conn: conn} do
      expect(NimbleZTA.Cloudflare, :authenticate, fn _name, _conn -> exit(:noproc) end)

      assert conn |> get("/admin/dashboard") |> response(503)
    end
  end

  defp cf_token(claims) do
    generate_jwt_token(random_string(), Map.merge(%{exp: System.os_time(:second) + 60}, claims))
  end

  defp using_cf_token(conn, token), do: put_req_header(conn, "cf-access-jwt-assertion", token)

  defp using_basic_auth(conn, username, password) do
    header_content = "Basic " <> Base.encode64("#{username}:#{password}")
    put_req_header(conn, "authorization", header_content)
  end
end
