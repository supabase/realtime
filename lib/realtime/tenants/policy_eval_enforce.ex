defmodule Realtime.Tenants.PolicyEvalEnforce do
  @moduledoc """
  Lets `PolicyEval.decide/3` answer a private-channel authorization check

  Used in `Realtime.Tenants.Authorization` instead of the tenant's database, for tenants with the
  `"policy_eval_enforce"` feature flag on. Without the flag, `read/4` and `write/4` return `:fallback`
  at once: no cache access, no telemetry. `:fallback` then goes to the "real" database-based check.

  With the feature flag turned on, the tenant's snapshot from `Realtime.Tenants.PolicyEvalCache`
  decides every extension of the call.
  The answer is `{:ok, [{extension, allowed?}, ...]}` in the order of `extensions`, only
  when every extension was decided. Anything else is `:fallback` for the whole call, and the caller
  runs the real check: a policy_eval fallback for any extension, an env that couldn't be built, no
  snapshot. `realtime.authorize` checks all extensions in one round trip, so a partial decision would
  save nothing.

  Without a cached snapshot the call waits for a load, which waits for a connection
  (`PolicyEvalCache.fetch/3` with `queue: true`). Concurrent calls share that load. With
  `cached_only: true` nothing is loaded or refreshed, and only a snapshot the cache holds decides:
  `Authorization` passes it while the tenant's rate limit for authorization errors is triggered, when
  the database must not get more work.

  It never returns an error and never raises into its caller. An exception while deciding is a
  `:fallback`, logged as `PolicyEvalEnforceException` with the tenant id in the message, not in logger
  metadata, so it doesn't reach the tenant's logs, and only the exception's module, never its message,
  which can hold policy or input content.

  The main difference from the real check is about staleness. Policy changes take effect when the snapshot
  is refreshed, at the latest after its `max_age`, see `Realtime.Tenants.PolicyEvalCache`
  (default 10 minutes, but for a tenant with active users usually after `refresh_after` which defaults to 5 minutes).

  Telemetry, per operation (`[:realtime, :tenants, :policy_eval, :enforce, :read | :write, ...]`):

    * the bare event, once per extension: metadata carries `outcome` (`:allow`, `:deny`, `:fallback`
      or `:unavailable`, when there is no snapshot), `reason`, for a `:fallback` the bounded category
      of why (`PolicyEval.Reason.category/1`) and `:none` for every other outcome, and `role`, the
      caller's role as `PolicyEval.Profile.reported_role/2` keeps it, `:none` without one
    * `:call`, once per call: `result` is `:decided` when no database check is needed, `:fallback`
      when it is. The count of `:decided` is how many database checks this saved
    * `:timing`, once per call: `enforce_duration`, in native time units, cache fetch included. A cold
      cache waits for a load, which can queue for a connection
    * `:exception`, when deciding raised
  """
  use Realtime.Logs

  alias Realtime.FeatureFlags
  alias Realtime.Telemetry
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.PolicyEvalCache
  alias Realtime.Tenants.PolicyEvalCache.Entry
  alias Realtime.Tenants.PolicyEvalEnv
  alias Realtime.Tenants.PolicyEvalProfile

  @flag "policy_eval_enforce"
  @event [:realtime, :tenants, :policy_eval, :enforce]

  @type decisions :: {:ok, [{Authorization.extension(), boolean()}]} | :fallback

  @doc "Decides a read for every extension, or `:fallback`. For `cached_only:` see the moduledoc."
  @spec read(DBConnection.conn(), Authorization.t(), [Authorization.extension()], cached_only: boolean()) ::
          decisions()
  def read(db_conn, authorization_context, extensions, opts \\ []),
    do: run(db_conn, authorization_context, extensions, :read, opts)

  @doc """
  Decides a write for every extension, or `:fallback`.

  `:persistence` is decided like the others, against the same snapshot. For `cached_only:` see the moduledoc.
  """
  @spec write(DBConnection.conn(), Authorization.t(), [Authorization.extension()], cached_only: boolean()) ::
          decisions()
  def write(db_conn, authorization_context, extensions, opts \\ []),
    do: run(db_conn, authorization_context, extensions, :write, opts)

  defp run(db_conn, authorization_context, extensions, operation, opts) do
    tenant_id = authorization_context.tenant_id

    if FeatureFlags.enabled?(@flag, tenant_id) do
      {duration, result} =
        :timer.tc(fn -> decide(db_conn, authorization_context, extensions, operation, opts) end, :native)

      Telemetry.execute(@event ++ [operation, :call], %{count: 1}, %{
        tenant: tenant_id,
        result: telemetry_call_result(result)
      })

      Telemetry.execute(@event ++ [operation, :timing], %{enforce_duration: duration}, %{tenant: tenant_id})

      result
    else
      :fallback
    end
  end

  defp telemetry_call_result({:ok, _decisions}), do: :decided
  defp telemetry_call_result(:fallback), do: :fallback

  defp decide(db_conn, authorization_context, extensions, operation, opts) do
    tenant_id = authorization_context.tenant_id

    case snapshot_entry(db_conn, tenant_id, opts) do
      {:ok, entry} ->
        extensions
        |> Enum.map(&{&1, decide_extension(entry, authorization_context, &1, operation)})
        |> all_or_nothing()

      {:error, _reason} ->
        role = reported_role(PolicyEvalProfile.profile(), authorization_context.role)
        Enum.each(extensions, &emit_outcome_telemetry(operation, tenant_id, &1, :unavailable, role))
        :fallback
    end
  rescue
    exception ->
      # Only the exception's module, see the moduledoc.
      log_warning(
        "PolicyEvalEnforceException",
        %{tenant_id: authorization_context.tenant_id, operation: operation, exception: exception.__struct__}
      )

      metadata = %{tenant: authorization_context.tenant_id, reason: exception}
      Telemetry.execute(@event ++ [operation, :exception], %{}, metadata)
      :fallback
  end

  defp snapshot_entry(db_conn, tenant_id, opts) do
    if Keyword.get(opts, :cached_only, false),
      do: PolicyEvalCache.cached(tenant_id),
      else: PolicyEvalCache.fetch(db_conn, tenant_id, queue: true)
  end

  defp decide_extension(%Entry{snapshot: snapshot}, authorization_context, extension, operation) do
    decision =
      case PolicyEvalEnv.build(authorization_context, extension) do
        {:ok, env} -> PolicyEval.decide(snapshot, env, operation)
        {:error, reason} -> {:fallback, reason}
      end

    role = reported_role(snapshot.profile, authorization_context.role)
    emit_outcome_telemetry(operation, authorization_context.tenant_id, extension, decision, role)
    decision
  end

  # `decision` is what `PolicyEval.decide/3` returned, or `:unavailable` without a snapshot.
  defp emit_outcome_telemetry(operation, tenant_id, extension, decision, role) do
    {outcome, reason} = telemetry_outcome_and_reason(decision)

    Telemetry.execute(@event ++ [operation], %{}, %{
      tenant: tenant_id,
      extension: extension,
      outcome: outcome,
      reason: reason,
      role: role
    })
  end

  # Only a fallback has a reason. Every other outcome reports `:none`, as `PolicyEvalShadow` does, so
  # the metrics of both can be queried the same way.
  defp telemetry_outcome_and_reason({:fallback, reason}), do: {:fallback, PolicyEval.Reason.category(reason)}
  defp telemetry_outcome_and_reason(outcome) when outcome in [:allow, :deny, :unavailable], do: {outcome, :none}

  defp all_or_nothing(decisions) do
    if Enum.all?(decisions, fn {_extension, decision} -> decision in [:allow, :deny] end) do
      {:ok, Enum.map(decisions, fn {extension, decision} -> {extension, decision == :allow} end)}
    else
      :fallback
    end
  end

  defp reported_role(profile, role) do
    case PolicyEval.Profile.reported_role(profile, role) do
      nil -> :none
      reported -> reported
    end
  end
end
