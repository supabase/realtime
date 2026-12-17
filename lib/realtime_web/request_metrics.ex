defmodule RealtimeWeb.RequestMetrics do
  @moduledoc """
  Records one outcome per client request, or one per message for a request that carries several.

  Every request, or message, ends in exactly one of four outcomes:

    * `:success` - handled
    * `:rejected` - refused because of the client's request: policy deny, payload too large,
      or rate limit
    * `:internal_failure` - Realtime failed: a crash or an unexpected error
    * `:upstream_failure` - a dependency failed: tenant database or connection pool

  An outcome is a value, either `:success` or `{kind, reason}`. The code that handles a request
  returns its outcome next to its result, and `track/4` records it. A request that replies later
  returns `:deferred` instead, and records its outcome with `record/4` when it replies. A success
  has no reason of its own, so the reason `:none` appears only on a success.
  """

  alias RealtimeWeb.ErrorCatalog.ClientError

  @type request :: :join | :broadcast | :presence | :access_token | :postgres_changes
  @type transport :: :ws | :http
  @type kind :: :rejected | :internal_failure | :upstream_failure
  @type outcome :: :success | {kind(), atom()}
  @type outcomes :: outcome() | [outcome()]
  @type tenant :: String.t()

  @event [:realtime, :client_request]

  @doc """
  Returns the telemetry event name, [:realtime, :client_request].

  The metadata carries `:request`, `:transport`, `:outcome`, `:reason` and `:tenant`.
  """
  def event, do: @event

  @doc """
  Runs `fun.()`, which must return `{result, outcomes}`, and emits one event for each outcome,
  unless it returns `:deferred`.

  `outcomes` is one outcome, or a list of them for a request that carries several messages. The
  outcomes are recorded and `result` is returned untouched, so the caller gets the same result it
  would get without tracking.

  If `fun` raised, exited, or threw, `{:internal_failure, kind}` is emitted, where `kind` is `:error`,
  `:exit` or `:throw`. The exception is re-raised with `:erlang.raise/3` so the caller crashes
  exactly as it does today.
  """
  @spec track(request(), transport(), tenant(), (-> {result, outcomes() | :deferred})) :: result when result: term()
  def track(request, transport, tenant, fun) do
    fun.()
  catch
    kind, reason ->
      record(request, transport, tenant, {:internal_failure, kind})
      :erlang.raise(kind, reason, __STACKTRACE__)
  else
    {result, :deferred} ->
      result

    {result, outcomes} ->
      outcomes |> List.wrap() |> Enum.each(&record(request, transport, tenant, &1))
      result
  end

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

  @doc """
  Maps a `BroadcastHandler` error code to an outcome.
  """
  @spec classify_broadcast_error(atom()) :: {kind(), atom()}
  def classify_broadcast_error(code) do
    case code do
      :unauthorized -> {:rejected, code}
      :unprocessable_entity -> {:rejected, code}
      :realtime_disabled_for_tenant -> {:rejected, code}
      :private_only -> {:rejected, code}
      :message_per_second_rate_limit_reached -> {:rejected, code}
      :payload_size_exceeded -> {:rejected, code}
      :persistence_invalid_ttl -> {:rejected, code}
      :persistence_unauthorized -> {:rejected, code}
      :persistence_buffer_full -> {:rejected, code}
      :persistence_rate_limit -> {:rejected, code}
      :rls_policy_error -> {:upstream_failure, code}
      :query_canceled -> {:upstream_failure, code}
      :unable_to_connect_to_project -> {:upstream_failure, code}
      :database_lack_of_connections -> {:upstream_failure, code}
      :database_connection_rate_limit_reached -> {:upstream_failure, code}
      :initializing_project_connection -> {:upstream_failure, code}
      :increase_connection_pool -> {:upstream_failure, code}
      :persistence_failed -> {:upstream_failure, code}
      :persistence_unavailable -> {:upstream_failure, code}
      :persistence_timeout -> {:upstream_failure, code}
      _ -> {:internal_failure, code}
    end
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
