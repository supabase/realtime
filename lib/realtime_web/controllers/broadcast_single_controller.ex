defmodule RealtimeWeb.BroadcastSingleController do
  @moduledoc """
  Controller for single broadcast API endpoint.

  This API sends a single broadcast message using URL path parameters for topic and event.
  Supports both JSON and binary payloads via Content-Type header. A JSON payload can be any JSON value:
  an object, an array, a string, a number, a boolean or null.
  """
  use RealtimeWeb, :controller
  use OpenApiSpex.ControllerSpecs
  use Realtime.Logs

  alias Realtime.Messages
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.SingleBroadcast
  alias RealtimeWeb.BroadcastHttpErrors
  alias RealtimeWeb.Channels.Payloads.FlexibleBoolean
  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.ErrorCatalog.ClientError
  alias RealtimeWeb.OpenApiSchemas.EmptyResponse
  alias RealtimeWeb.OpenApiSchemas.BroadcastSingleJsonParams
  alias RealtimeWeb.OpenApiSchemas.BroadcastSingleBinaryParams
  alias RealtimeWeb.OpenApiSchemas.TooManyRequestsResponse
  alias RealtimeWeb.OpenApiSchemas.UnprocessableEntityResponse
  alias RealtimeWeb.RequestMetrics

  action_fallback(RealtimeWeb.FallbackController)

  operation(:broadcast,
    summary: "Broadcasts a single message",
    parameters: [
      token: [
        in: :header,
        name: "Authorization",
        schema: %OpenApiSpex.Schema{type: :string},
        required: true,
        example:
          "Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJpYXQiOjE2ODAxNjIxNTR9.U9orU6YYqXAtpF8uAiw6MS553tm4XxRzxOhz2IwDhpY"
      ],
      topic: [
        in: :path,
        name: "topic",
        schema: %OpenApiSpex.Schema{type: :string},
        required: true,
        example: "room:123"
      ],
      event: [
        in: :path,
        name: "event",
        schema: %OpenApiSpex.Schema{type: :string},
        required: true,
        example: "message",
        description: "Event name for the broadcast"
      ],
      private: [
        in: :query,
        name: "private",
        schema: %OpenApiSpex.Schema{type: :boolean},
        required: false,
        example: false,
        description:
          "Whether this is a private broadcast (requires RLS authorization). Defaults to false. " <>
            "`true` and `false` are read in any case, and any other value returns 422."
      ],
      persist: [
        in: :query,
        name: "persist",
        schema: %OpenApiSpex.Schema{type: :boolean, default: false},
        required: false,
        example: true,
        description:
          "Store the broadcast in realtime.messages for #{Messages.max_ttl_seconds()} seconds " <>
            "(requires private and RLS authorization). Defaults to false."
      ],
      "persist[ttl]": [
        in: :query,
        name: "persist[ttl]",
        schema: %OpenApiSpex.Schema{type: :integer, minimum: 1, maximum: Messages.max_ttl_seconds()},
        required: false,
        example: 3600,
        description:
          "Seconds to keep the broadcast in realtime.messages, from 1 to #{Messages.max_ttl_seconds()}. " <>
            "Setting it persists the broadcast, so `persist=true` isn't needed. Values outside the range return 422. " <>
            "If both `persist` and `persist[ttl]` are sent, the one that comes last in the query string wins."
      ]
    ],
    request_body: %OpenApiSpex.RequestBody{
      description: "Broadcast message payload. Supports both JSON (any JSON value) and binary formats.",
      required: true,
      content: %{
        "application/json" => %OpenApiSpex.MediaType{
          schema: BroadcastSingleJsonParams,
          example: %{"text" => "hello world", "user" => "alice"}
        },
        "application/octet-stream" => %OpenApiSpex.MediaType{
          schema: BroadcastSingleBinaryParams
        }
      }
    },
    responses: %{
      202 => EmptyResponse.response(),
      401 => EmptyResponse.response(),
      403 => EmptyResponse.response(),
      415 => EmptyResponse.response(),
      422 => UnprocessableEntityResponse.response(),
      429 => TooManyRequestsResponse.response()
    }
  )

  def broadcast(%{assigns: %{tenant: tenant}} = conn, %{"topic" => topic, "event" => event}) do
    # Read from the query string only: Plug merges JSON body keys into params, so a payload
    # with a "private" or "persist" key would otherwise change how it is broadcast
    auth_params = build_auth_params(conn, tenant)

    with :ok <- handle_broadcast(conn, auth_params, tenant, topic, event),
         do: send_resp(conn, :accepted, "")
  end

  # Records the outcome of the request. An error is logged here and replied to by RealtimeWeb.FallbackController.
  defp handle_broadcast(conn, auth_params, tenant, topic, event) do
    with {:ok, private} <- parse_private(conn.query_params),
         {:ok, persist} <- parse_persist(conn.query_params),
         {:ok, payload, content_type} <- payload(conn),
         :ok <-
           SingleBroadcast.broadcast(auth_params, tenant, topic, event, payload, content_type,
             private: private,
             persist: persist
           ) do
      RequestMetrics.record(:broadcast, :http, tenant.external_id, :success)
    else
      error ->
        client_error = ErrorCatalog.lookup(error)
        log_client_error(BroadcastHttpErrors.log_as(client_error))
        RequestMetrics.record(:broadcast, :http, tenant.external_id, client_error)
        {:error, client_error}
    end
  catch
    class, reason ->
      RequestMetrics.record(:broadcast, :http, tenant.external_id, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  defp log_client_error(nil), do: :ok

  defp log_client_error(%ClientError{code: code} = client_error),
    do: log_error(code, ClientError.log_text(client_error))

  # The payload can be any JSON value, the same as realtime.send(). The JSON parser keeps the decoded body
  # in conn.private, because body_params can't tell the array `[1]` from the object `{"_json": [1]}`.
  defp payload(%{private: %{realtime_binary_body: body}}), do: {:ok, body, :binary}
  defp payload(%{private: %{realtime_json_body: body}}), do: {:ok, body, :json}
  # Plug.Parsers skips a conn whose body_params are already set, for example a Phoenix.ConnTest post
  # with a map body. Such a body is always an object, so body_params is the payload.
  defp payload(conn), do: {:ok, conn.body_params, :json}

  # The query string carries the same `persist` shape as the WebSocket frame, except that Plug decodes
  # every value as a string: `persist=true` and `persist[ttl]=3600`.
  defp parse_persist(params) do
    case Messages.parse_persist(params["persist"]) do
      {:error, :invalid_ttl} ->
        {:error, :persistence_invalid_ttl}

      persist ->
        persist
    end
  end

  defp build_auth_params(conn, tenant) do
    Authorization.build_authorization_params(%{
      tenant_id: tenant.external_id,
      tenant_region: Realtime.Telemetry.tenant_region(tenant),
      headers: conn.req_headers,
      claims: conn.assigns.claims,
      role: conn.assigns.role,
      sub: conn.assigns.sub
    })
  end

  # Read like `config.private` on a channel join. Reading an unknown value as false would send a
  # message meant for a private channel to the public one.
  defp parse_private(%{"private" => private}) do
    case FlexibleBoolean.cast(private) do
      {:ok, private} -> {:ok, private}
      :error -> {:error, :invalid_private}
    end
  end

  defp parse_private(_params), do: {:ok, false}
end
