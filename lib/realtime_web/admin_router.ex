defmodule RealtimeWeb.AdminRouter do
  @moduledoc """
  Routes of `RealtimeWeb.AdminEndpoint`: the admin dashboard and a healthcheck for load balancers.
  See `RealtimeWeb.Dashboard`.
  """
  use RealtimeWeb, :router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :dashboard_admin do
    plug(RealtimeWeb.Plugs.DashboardAuth)
  end

  get("/healthcheck", RealtimeWeb.PageController, :healthcheck)

  scope "/admin" do
    pipe_through [:browser, :dashboard_admin]

    live_dashboard("/dashboard", RealtimeWeb.Dashboard.live_dashboard_options())
  end
end
