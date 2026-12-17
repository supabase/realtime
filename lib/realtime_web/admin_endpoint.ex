defmodule RealtimeWeb.AdminEndpoint do
  @moduledoc """
  A separate HTTP listener for the admin dashboard. `Realtime.Application` starts it only when
  `ADMIN_PORT` is set. See `RealtimeWeb.Dashboard`.

  It has its own session cookie and LiveView signing salt, so a session or LiveView token issued here
  is not valid on `RealtimeWeb.Endpoint`, and the reverse.
  """
  use Phoenix.Endpoint, otp_app: :realtime
  alias RealtimeWeb.Plugs.BaggageRequestId

  @session_options [
    store: :cookie,
    key: "_realtime_admin_key",
    signing_salt: "q3Lr7XkA"
  ]

  # The LiveView socket accepts unauthenticated connections, so keep frames small.
  # LiveView messages fit well within 64 KiB.
  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options], max_frame_size: 65_536]

  plug Phoenix.LiveDashboard.RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"

  plug BaggageRequestId

  plug Plug.Telemetry,
    event_prefix: [:phoenix, :endpoint],
    log: {RealtimeWeb.Endpoint, :log_level, []}

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug RealtimeWeb.AdminRouter
end
