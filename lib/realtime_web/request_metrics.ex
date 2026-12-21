defmodule RealtimeWeb.RequestMetrics do
  @moduledoc """
  Records one outcome for each client request. An HTTP batch broadcast records one outcome for each message.

  The requests are:

    * `:connect` - the WebSocket connect
    * `:join` - a channel join
    * `:broadcast` - a broadcast, over WebSocket or HTTP
    * `:presence` - a presence message
    * `:access_token` - an access token refresh
    * `:postgres_changes` - the subscribe of the postgres_changes bindings of a channel

  Every request, or message, ends in exactly one of four outcomes:

    * `:success` - handled
    * `:rejected` - refused because of the client's request: an invalid token or params, a policy deny,
      a payload too large, or a rate limit
    * `:internal_failure` - Realtime failed: a crash or an unexpected error
    * `:upstream_failure` - a dependency failed: the tenant database or its connection pool

  The entry path of a request records its outcome with `record/4` when it replies. A failure is the
  `RealtimeWeb.ErrorCatalog.ClientError` of the error: its `kind` is the outcome, and its code is the
  reason. A crash is `{:internal_failure, class}`, where `class` is `:error`, `:exit` or `:throw`. A
  success has no reason of its own, so the reason `:none` appears only on a success.

  Some requests have no reply, or a reply that comes later:

    * A broadcast that waits for its persisted result records when the result comes.
    * A postgres_changes subscribe records on the first postgres_changes push that the client sees:
      "Subscribed to PostgreSQL" or an error. The channel retries some errors without a push. When no push
      comes within `:postgres_changes_wait_max_timeout`, the channel records the `postgres_subscribe_timeout`
      error.
    * A join that waits for the postgres_changes subscribe and fails on it records the error for the join
      and for the subscribe.
    * A throttled access token refresh records when the channel applies it. A refresh that a newer one
      replaces records nothing. A refresh that does no work records nothing: an API key, the current token,
      no token, or the token that the channel already holds.

  The channel re-checks its access token on a timer. The re-check is not a client request, so it records
  nothing.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @type request :: :connect | :join | :broadcast | :presence | :access_token | :postgres_changes
  @type transport :: :ws | :http
  @type kind :: :rejected | :internal_failure | :upstream_failure
  @type outcome :: :success | {kind(), atom()}
  @type tenant :: String.t()

  @event [:realtime, :client_request]

  @doc """
  Returns the telemetry event name, [:realtime, :client_request].

  The metadata carries `:request`, `:transport`, `:outcome`, `:reason` and `:tenant`.
  """
  def event, do: @event

  @doc """
  Emits one event for a request with the given outcome.

  A `:success` is recorded with the reason `:none`. A failure is recorded with the kind and
  reason it carries. A `ClientError` is recorded with its `kind`, and its `code` underscored as the
  reason, for example `UnableToConnectToProject` gives `:unable_to_connect_to_project`.
  `{:success, :none}` is not an outcome and raises `FunctionClauseError`.
  """
  @spec record(request(), transport(), tenant(), outcome() | ClientError.t()) :: :ok
  def record(request, transport, tenant, :success) do
    emit(request, transport, tenant, :success, :none)
  end

  def record(request, transport, tenant, %ClientError{kind: kind, code: code}) do
    emit(request, transport, tenant, kind, code |> Macro.underscore() |> String.to_atom())
  end

  def record(request, transport, tenant, {kind, reason}) when kind != :success do
    emit(request, transport, tenant, kind, reason)
  end

  defp emit(request, transport, tenant, outcome, reason) do
    :telemetry.execute(@event, %{count: 1}, %{
      request: request,
      transport: transport,
      outcome: outcome,
      reason: reason,
      tenant: tenant
    })
  end
end
