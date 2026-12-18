defmodule RealtimeWeb.AdminEndpointTest do
  # async: false - starts the named RealtimeWeb.AdminEndpoint and changes the :realtime app env
  use RealtimeWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  @endpoint RealtimeWeb.AdminEndpoint

  setup do
    user = random_string()
    password = random_string()

    Application.put_env(:realtime, :dashboard_auth, :basic_auth)
    Application.put_env(:realtime, :dashboard_credentials, {user, password})
    Application.put_env(:realtime, :admin_port, 4999)

    on_exit(fn ->
      Application.delete_env(:realtime, :dashboard_auth)
      Application.delete_env(:realtime, :dashboard_credentials)
      Application.delete_env(:realtime, :admin_port)
    end)

    start_supervised!(RealtimeWeb.AdminEndpoint)

    %{user: user, password: password}
  end

  describe "admin endpoint" do
    test "serves the dashboard with credentials", %{conn: conn, user: user, password: password} do
      path = conn |> using_basic_auth(user, password) |> get("/admin/dashboard") |> redirected_to(302)

      conn = conn |> recycle() |> using_basic_auth(user, password) |> get(path)

      assert html_response(conn, 200) =~ "Dashboard"
    end

    test "mounts the dashboard over its own LiveView socket", %{conn: conn, user: user, password: password} do
      conn = using_basic_auth(conn, user, password)

      assert {:ok, _view, html} = live(conn, "/admin/dashboard/home")
      assert html =~ "Dashboard"
    end

    test "returns 401 without credentials", %{conn: conn} do
      assert conn |> get("/admin/dashboard") |> response(401)
    end

    test "answers the healthcheck", %{conn: conn} do
      assert conn |> get("/healthcheck") |> text_response(200) == "ok"
    end

    test "does not serve the client API", %{conn: conn} do
      assert conn |> get("/api/tenants") |> response(404)
      assert conn |> get("/api/ping") |> response(404)
    end
  end

  describe "main endpoint when ADMIN_PORT is set" do
    test "returns 404 for the dashboard even with credentials", %{conn: conn, user: user, password: password} do
      conn = conn |> using_basic_auth(user, password) |> dispatch(RealtimeWeb.Endpoint, :get, "/admin/dashboard")

      assert response(conn, 404)
    end

    test "still serves the healthcheck", %{conn: conn} do
      assert conn |> dispatch(RealtimeWeb.Endpoint, :get, "/healthcheck") |> text_response(200) == "ok"
    end
  end

  defp using_basic_auth(conn, username, password) do
    put_req_header(conn, "authorization", "Basic " <> Base.encode64("#{username}:#{password}"))
  end
end
