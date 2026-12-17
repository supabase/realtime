defmodule RealtimeWeb.BroadcastController do
  use RealtimeWeb, :controller
  use OpenApiSpex.ControllerSpecs
  require Logger

  alias Realtime.Tenants.BatchBroadcast
  alias RealtimeWeb.ErrorCatalog
  alias RealtimeWeb.OpenApiSchemas.EmptyResponse
  alias RealtimeWeb.OpenApiSchemas.TenantBatchParams
  alias RealtimeWeb.OpenApiSchemas.TooManyRequestsResponse
  alias RealtimeWeb.OpenApiSchemas.UnprocessableEntityResponse
  alias RealtimeWeb.RequestMetrics

  action_fallback(RealtimeWeb.FallbackController)

  operation(:broadcast,
    summary: "Broadcasts a batch of messages",
    parameters: [
      token: [
        in: :header,
        name: "Authorization",
        schema: %OpenApiSpex.Schema{type: :string},
        required: true,
        example:
          "Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJpYXQiOjE2ODAxNjIxNTR9.U9orU6YYqXAtpF8uAiw6MS553tm4XxRzxOhz2IwDhpY"
      ]
    ],
    request_body: TenantBatchParams.params(),
    responses: %{
      202 => EmptyResponse.response(),
      403 => EmptyResponse.response(),
      422 => UnprocessableEntityResponse.response(),
      429 => TooManyRequestsResponse.response()
    }
  )

  def broadcast(%{assigns: %{tenant: tenant}} = conn, attrs) do
    with :ok <- handle_broadcast(conn, tenant, attrs), do: send_resp(conn, :accepted, "")
  end

  # Records one outcome for each message. RealtimeWeb.FallbackController replies to an error.
  defp handle_broadcast(conn, tenant, attrs) do
    case BatchBroadcast.broadcast(conn, tenant, attrs) do
      {:ok, results} ->
        Enum.each(results, &record(tenant, &1))

      {:error, error, results} ->
        Enum.each(results, &record(tenant, &1))
        {:error, ErrorCatalog.lookup(error)}
    end
  catch
    class, reason ->
      RequestMetrics.record(:broadcast, :http, tenant.external_id, {:internal_failure, class})
      :erlang.raise(class, reason, __STACKTRACE__)
  end

  defp record(tenant, :ok), do: RequestMetrics.record(:broadcast, :http, tenant.external_id, :success)

  defp record(tenant, error),
    do: RequestMetrics.record(:broadcast, :http, tenant.external_id, ErrorCatalog.lookup(error))
end
