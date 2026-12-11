defmodule Realtime.Tenants.PolicyEvalEnforceParityTest do
  # Every scenario of the differential test (test/support/policy_eval_scenarios.ex), asked through
  # Realtime.Tenants.Authorization with enforce mode on. Where enforce decides a call, its answer has
  # to be the one realtime.authorize gives for the same call.
  #
  # The differential test proves the library against Postgres. This one proves what Realtime puts
  # around it under enforce: the env built from an authorization context, a decision for every
  # extension of a call or for none, and the mapping to Policies, with :persistence.
  #
  # A scenario runs as in the differential test: in a transaction that rolls back, its policies
  # replace the ones on realtime.messages, the snapshot input is read and realtime.authorize is asked.
  # The snapshot then goes into the cache as the tenant's, and Authorization is asked. A call that
  # enforce doesn't decide falls back to the tenant database, which no longer has the scenario's
  # policies, so that answer isn't compared.
  use Realtime.DataCase, async: true
  use Mimic

  alias PolicyEval.Snapshot
  alias Realtime.Database
  alias Realtime.FeatureFlags
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.PolicyEvalCache
  alias Realtime.Tenants.PolicyEvalCache.Entry
  alias Realtime.Tenants.PolicyEvalLoader
  alias Realtime.Tenants.PolicyEvalProfile

  # A read asks for both, as a join does. A write asks for everything a write can ask for.
  @read_extensions [:broadcast, :presence]
  @write_extensions [:broadcast, :presence, :persistence]

  # As in Realtime.Tenants.Authorization
  @authorize_query """
  SELECT read_allowed, write_allowed
  FROM realtime.authorize(
    role_name => $1,
    topic_name => $2,
    claims => $3,
    sub => $4,
    headers => $5,
    read_extensions => $6,
    write_extensions => $7
  )
  """

  # precaution for CI, locally the entire file runs in ~13.5 seconds which honestly surprised me
  @tag timeout: 600_000
  test "where enforce decides a call, it answers as realtime.authorize does" do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
    %{rows: [[version_num]]} = Postgrex.query!(db_conn, "SELECT current_setting('server_version_num')::int", [])
    enforce_on()
    attach_enforce_calls(tenant.external_id)

    results =
      for scenario <- PolicyEvalScenarios.all(version_num),
          context = authorization_context(tenant.external_id, scenario.env),
          result <- run_scenario(db_conn, scenario, context),
          do: result

    disagreements = for {:disagreement, message} <- results, do: message
    assert disagreements == [], Enum.join(disagreements, "\n")

    # Not only "no disagreement": most calls are decided, avoids a change that falls back on everything
    # being a false positive
    decided = Enum.count(results, &(&1 == :decided))
    assert decided > length(results) / 2, "only #{decided} of #{length(results)} calls were decided"
  end

  defp enforce_on do
    stub(FeatureFlags, :enabled?, fn
      "policy_eval_enforce", _tenant_id -> true
      _flag, _tenant_id -> false
    end)
  end

  # Whether enforce decided a call, as a message per call. The call runs in the test process, so the
  # message is there when the call returns.
  # As we automatically fall back to the "real" database implementation, a comparison without telemetry
  # would swallow all fallback/undecided scenarios, hence this is used to gather the results.
  defp attach_enforce_calls(tenant_id) do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}
    events = for operation <- [:read, :write], do: [:realtime, :tenants, :policy_eval, :enforce, operation, :call]

    :telemetry.attach_many(
      handler_id,
      events,
      fn [_, _, _, _, operation, :call], _measurements, metadata, _config ->
        if metadata.tenant == tenant_id, do: send(test_pid, {:enforce_call, operation, metadata.result})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  # The environment of a scenario as an authorization context, or nil when it can't be one: Realtime
  # builds the claims and the headers from maps, uses one role for the role and for its claim, and
  # the row has the topic of the channel.
  defp authorization_context(tenant_id, env) do
    with true <- env.claim_role == env.role and env.row_topic == env.topic,
         true <- is_binary(env.claims) and is_binary(env.headers),
         {:ok, %{} = claims} <- Jason.decode(env.claims),
         {:ok, %{} = headers} <- Jason.decode(env.headers) do
      Authorization.build_authorization_params(%{
        tenant_id: tenant_id,
        topic: env.topic,
        headers: Map.to_list(headers),
        claims: claims,
        role: env.role,
        sub: env.sub
      })
    else
      _ -> nil
    end
  end

  # One result per call, the read and the write: :decided, :fallback or {:disagreement, message}
  defp run_scenario(db_conn, scenario, context) do
    {:error, {:rolled_back, {input, real}}} =
      Postgrex.transaction(
        db_conn,
        fn conn ->
          Enum.each(scenario.setup, &Postgrex.query!(conn, &1, []))

          %{rows: rows} =
            Postgrex.query!(conn, "SELECT polname FROM pg_policy WHERE polrelid = 'realtime.messages'::regclass", [])

          Enum.each(rows, fn [policy] ->
            Postgrex.query!(conn, ~s(DROP POLICY "#{String.replace(policy, ~s("), ~s(""))}" ON realtime.messages), [])
          end)

          Enum.each(scenario.policies, &Postgrex.query!(conn, &1, []))
          input = PolicyEvalLoader.read(conn)

          real = %{
            read: authorize(conn, context, @read_extensions, []),
            write: authorize(conn, context, [], @write_extensions)
          }

          Postgrex.rollback(conn, {:rolled_back, {input, real}})
        end,
        timeout: 60_000
      )

    entry = Entry.new(Snapshot.new(input, PolicyEvalProfile.profile()), :ttl, Entry.now())
    {:ok, true} = Cachex.put(PolicyEvalCache, context.tenant_id, entry)

    read = Authorization.get_read_authorizations(%Policies{}, db_conn, context)
    assert_received {:enforce_call, :read, read_result}
    write = Authorization.get_write_authorizations(%Policies{}, db_conn, context, @write_extensions)
    assert_received {:enforce_call, :write, write_result}

    [
      compare(scenario, :read, read_result, real.read, read),
      compare(scenario, :write, write_result, real.write, write)
    ]
  end

  defp compare(_scenario, _operation, :fallback, _real, _answer), do: :fallback

  defp compare(scenario, operation, :decided, real, answer) do
    case {real, answer} do
      {{:ok, allowed}, {:ok, %Policies{} = policies}} ->
        if allowed(policies, operation) == allowed,
          do: :decided,
          else: disagreement(scenario, operation, real, allowed(policies, operation))

      _ ->
        disagreement(scenario, operation, real, answer)
    end
  end

  defp disagreement(scenario, operation, real, enforce) do
    {:disagreement,
     "[#{scenario.group}] #{scenario.name}, #{operation}: realtime.authorize #{inspect(real)}, enforce #{inspect(enforce)}"}
  end

  # In the order of the extensions asked for
  defp allowed(%Policies{broadcast: broadcast, presence: presence}, :read), do: [broadcast.read, presence.read]

  defp allowed(%Policies{broadcast: broadcast, presence: presence}, :write),
    do: [broadcast.write, presence.write, broadcast.persist]

  # What Authorization sends to realtime.authorize for this context: the answers for the extensions
  # asked for, or the SQLSTATE when the call raises. In a savepoint, so that a call that raises
  # doesn't abort the transaction.
  defp authorize(conn, %Authorization{} = context, read_extensions, write_extensions) do
    params = [
      context.role,
      context.topic,
      Jason.encode!(context.claims),
      context.sub,
      context.headers |> Map.new() |> Jason.encode!(),
      Enum.map(read_extensions, &Atom.to_string/1),
      Enum.map(write_extensions, &Atom.to_string/1)
    ]

    case Postgrex.query(conn, @authorize_query, params, mode: :savepoint) do
      {:ok, %Postgrex.Result{rows: [[read_allowed, write_allowed]]}} -> {:ok, read_allowed ++ write_allowed}
      {:error, %Postgrex.Error{postgres: %{pg_code: sqlstate}}} -> {:error, sqlstate}
    end
  end
end
