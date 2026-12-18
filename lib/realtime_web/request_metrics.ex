defmodule RealtimeWeb.RequestMetrics do
  @moduledoc """
  Records one outcome per client request, or one per message for a request that carries several.

  Every request, or message, ends in exactly one of four outcomes:

    * `:success` - handled
    * `:rejected` - refused because of the client's request: policy deny, payload too large,
      or rate limit
    * `:internal_failure` - Realtime failed: a crash or an unexpected error
    * `:upstream_failure` - a dependency failed: tenant database or connection pool

  The entry path of a request records its outcome with `record/4` when it replies. A failure is the
  `RealtimeWeb.ErrorCatalog.ClientError` of the error: its `kind` is the outcome, and its code is the
  reason. A crash is `{:internal_failure, class}`, where `class` is `:error`, `:exit` or `:throw`. A
  success has no reason of its own, so the reason `:none` appears only on a success.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @type request :: :join | :broadcast | :presence | :access_token | :postgres_changes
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
