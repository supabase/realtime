defmodule RealtimeWeb.Plugs.DashboardAuth do
  @moduledoc """
  Authenticates admin dashboard requests with the method that `:dashboard_auth` names:
  `:basic_auth` or `:zta` (Cloudflare Access).

  Both `RealtimeWeb.Router` and `RealtimeWeb.AdminRouter` use this plug.
  """
  @behaviour Plug

  import Plug.Conn

  require Logger

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case Application.fetch_env!(:realtime, :dashboard_auth) do
      :zta ->
        zta_auth(conn)

      :basic_auth ->
        {user, password} = Application.fetch_env!(:realtime, :dashboard_credentials)
        Plug.BasicAuth.basic_auth(conn, username: user, password: password)
    end
  end

  defp zta_auth(conn) do
    {conn, user} = NimbleZTA.Cloudflare.authenticate(Realtime.ZTA, conn)
    if user && valid_zta_claims?(conn), do: conn, else: conn |> send_resp(403, "") |> halt()
  rescue
    error in ArgumentError ->
      Logger.error("ZTA authentication failed: #{Exception.message(error)}")
      conn |> send_resp(503, "") |> halt()
  end

  # NimbleZTA verified this header token but checks only its signature and issuer. Without the audience
  # check, a token issued for any other Access application of the same team would open the dashboard,
  # and NimbleZTA does not reject expired tokens either.
  defp valid_zta_claims?(conn) do
    audiences = Application.fetch_env!(:realtime, :dashboard_zta_audiences)

    with [token] <- get_req_header(conn, "cf-access-jwt-assertion"),
         {:ok, %{"aud" => aud, "exp" => exp}} when is_integer(exp) <- Joken.peek_claims(token) do
      exp > System.os_time(:second) and Enum.any?(List.wrap(aud), &(&1 in audiences))
    else
      _ -> false
    end
  end
end
