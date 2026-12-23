defmodule RealtimeWeb.Dashboard do
  @moduledoc "Where the admin dashboard (`/admin/dashboard`) is served."

  @doc "The port of the separate admin listener, or nil if the dashboard is served on the main endpoint."
  @spec admin_port() :: :inet.port_number() | nil
  def admin_port, do: Application.get_env(:realtime, :admin_port)

  @doc "Options for `Phoenix.LiveDashboard.Router.live_dashboard/2`, shared by both routers."
  def live_dashboard_options do
    [
      ecto_repos: [
        Realtime.Repo,
        Realtime.Repo.Replica.FRA,
        Realtime.Repo.Replica.IAD,
        Realtime.Repo.Replica.SIN,
        Realtime.Repo.Replica.SJC
      ],
      ecto_psql_extras_options: [long_running_queries: [threshold: "200 milliseconds"]],
      metrics: RealtimeWeb.Telemetry,
      additional_pages: [
        route_name: RealtimeWeb.Dashboard.ProcessDump,
        recon_trace: RealtimeWeb.Dashboard.ReconTrace,
        node_info: RealtimeWeb.Dashboard.NodeInfo,
        muster: RealtimeWeb.Dashboard.Muster,
        tenant_info: RealtimeWeb.Dashboard.TenantInfo,
        tenant_migrations: RealtimeWeb.Dashboard.TenantMigrations,
        sql_inspector: RealtimeWeb.Dashboard.SqlInspector,
        feature_flags: RealtimeWeb.Dashboard.FeatureFlags
      ]
    ]
  end
end
