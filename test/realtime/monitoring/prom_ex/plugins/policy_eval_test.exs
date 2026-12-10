defmodule Realtime.PromEx.Plugins.PolicyEvalTest do
  # The metrics have no tenant tag, so every test in this module shares the same series: each test
  # reads the value before acting and asserts on the difference, rather than on an absolute count.
  use Realtime.DataCase, async: false
  use Mimic

  import ExUnit.CaptureLog

  setup :set_mimic_from_context

  alias Realtime.FeatureFlags
  alias Realtime.PromEx.Plugins.PolicyEval, as: PolicyEvalPlugin
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.Authorization.Policies.BroadcastPolicies
  alias Realtime.Tenants.Authorization.Policies.PresencePolicies
  alias Realtime.Tenants.PolicyEvalCache
  alias Realtime.Tenants.PolicyEvalEnforce
  alias Realtime.Tenants.PolicyEvalProfile
  alias Realtime.Tenants.PolicyEvalShadow

  defmodule MetricsTest do
    use PromEx, otp_app: :realtime_test_policy_eval

    @impl true
    def plugins, do: [{PolicyEvalPlugin, poll_rate: 50}]
  end

  setup_all do
    start_supervised!(MetricsTest)
    :ok
  end

  defp context(tenant_id) do
    Authorization.build_authorization_params(%{
      tenant_id: tenant_id,
      topic: "room:1",
      headers: [],
      claims: %{"role" => "authenticated"},
      role: "authenticated",
      sub: nil
    })
  end

  defp always_allow_snapshot do
    PolicyEval.Snapshot.new(
      %{
        rls_enabled: true,
        rls_forced: false,
        roles: %{"authenticated" => %{bypass_rls: false, select: true, insert: true}},
        policies: [%{name: "p", cmd: "*", permissive: true, roles: ["authenticated"], qual: "true", with_check: nil}]
      },
      PolicyEvalProfile.profile()
    )
  end

  defp cached(snapshot, load_reason \\ :ttl),
    do: PolicyEvalCache.Entry.new(snapshot, load_reason, PolicyEvalCache.Entry.now())

  defp metric_value(metric, expected_tags \\ nil) do
    MetricsHelper.search(PromEx.get_metrics(MetricsTest), metric, expected_tags) || 0
  end

  test "counts a matching read decision and records shadow duration, without a tenant tag" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_shadow", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id -> {:ok, cached(always_allow_snapshot())} end)

    decision = "realtime_tenants_policy_eval_shadow_read_decisions_total"
    duration = "realtime_tenants_policy_eval_shadow_read_shadow_duration_count"
    tags = [outcome: "match", extension: "broadcast", reason: "none", role: "authenticated"]
    decisions_before = metric_value(decision, tags)
    durations_before = metric_value(duration)

    result = {:ok, %Policies{broadcast: %BroadcastPolicies{read: true}}}
    assert :ok = PolicyEvalShadow.read(:fake_conn, context(tenant_id), [:broadcast], result)

    assert_eventually metric_value(decision, tags) == decisions_before + 1
    assert_eventually metric_value(duration) == durations_before + 1
    refute PromEx.get_metrics(MetricsTest) |> IO.iodata_to_binary() =~ tenant_id
  end

  test "tags a fallback with the category of its reason and the caller's role" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_shadow", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id -> {:ok, cached(always_allow_snapshot())} end)

    decision = "realtime_tenants_policy_eval_shadow_read_decisions_total"
    tags = [outcome: "fallback", extension: "broadcast", reason: "role", role: "postgres"]
    before = metric_value(decision, tags)

    # postgres isn't a role policy_eval models, so it falls back with {:role, "postgres"}
    ctx = %{context(tenant_id) | role: "postgres", claims: %{"role" => "postgres"}}
    result = {:ok, %Policies{broadcast: %BroadcastPolicies{read: true}}}
    assert :ok = PolicyEvalShadow.read(:fake_conn, ctx, [:broadcast], result)

    assert_eventually metric_value(decision, tags) == before + 1
  end

  test "broadcast and presence decisions are counted as separate series" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_shadow", ^tenant_id -> true end)
    # Already reloaded for a mismatch, so presence's mismatch is final without another load.
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id -> {:ok, cached(always_allow_snapshot(), :mismatch)} end)
    reject(&PolicyEvalCache.reload/3)

    decision = "realtime_tenants_policy_eval_shadow_read_decisions_total"
    broadcast_tags = [outcome: "match", extension: "broadcast"]
    presence_tags = [outcome: "mismatch", extension: "presence"]
    broadcast_before = metric_value(decision, broadcast_tags)
    presence_before = metric_value(decision, presence_tags)

    result = {:ok, %Policies{broadcast: %BroadcastPolicies{read: true}, presence: %PresencePolicies{read: false}}}
    assert :ok = PolicyEvalShadow.read(:fake_conn, context(tenant_id), [:broadcast, :presence], result)

    assert_eventually metric_value(decision, broadcast_tags) == broadcast_before + 1
    assert_eventually metric_value(decision, presence_tags) == presence_before + 1
  end

  test "counts an unavailable snapshot" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_shadow", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id -> {:error, :boom} end)

    unavailable = "realtime_tenants_policy_eval_shadow_write_unavailable_total"
    before = metric_value(unavailable)

    assert :ok = PolicyEvalShadow.write(:fake_conn, context(tenant_id), [:broadcast], {:ok, %Policies{}})

    assert_eventually metric_value(unavailable) == before + 1
  end

  test "counts enforce decisions and calls and records their duration, without a tenant tag" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_enforce", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id, _opts -> {:ok, cached(always_allow_snapshot())} end)

    decision = "realtime_tenants_policy_eval_enforce_read_decisions_total"
    calls = "realtime_tenants_policy_eval_enforce_read_calls_total"
    duration = "realtime_tenants_policy_eval_enforce_read_enforce_duration_count"
    tags = [outcome: "allow", extension: "broadcast", reason: "none", role: "authenticated"]
    decisions_before = metric_value(decision, tags)
    calls_before = metric_value(calls, result: "decided")
    durations_before = metric_value(duration)

    assert {:ok, [broadcast: true]} = PolicyEvalEnforce.read(:fake_conn, context(tenant_id), [:broadcast])

    assert_eventually metric_value(decision, tags) == decisions_before + 1
    assert_eventually metric_value(calls, result: "decided") == calls_before + 1
    assert_eventually metric_value(duration) == durations_before + 1
    refute PromEx.get_metrics(MetricsTest) |> IO.iodata_to_binary() =~ tenant_id
  end

  test "counts an enforce call that fell back and an unavailable snapshot" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_enforce", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id, _opts -> {:error, :boom} end)

    decision = "realtime_tenants_policy_eval_enforce_write_decisions_total"
    calls = "realtime_tenants_policy_eval_enforce_write_calls_total"
    tags = [outcome: "unavailable", extension: "broadcast"]
    decisions_before = metric_value(decision, tags)
    calls_before = metric_value(calls, result: "fallback")

    assert :fallback = PolicyEvalEnforce.write(:fake_conn, context(tenant_id), [:broadcast])

    assert_eventually metric_value(decision, tags) == decisions_before + 1
    assert_eventually metric_value(calls, result: "fallback") == calls_before + 1
  end

  test "counts enforce calls that raised" do
    tenant_id = random_string()
    expect(FeatureFlags, :enabled?, fn "policy_eval_enforce", ^tenant_id -> true end)
    expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id, _opts -> raise "boom" end)

    exceptions = "realtime_tenants_policy_eval_enforce_read_exceptions_total"
    before = metric_value(exceptions)

    capture_log(fn -> assert :fallback = PolicyEvalEnforce.read(:fake_conn, context(tenant_id), [:broadcast]) end)

    assert_eventually metric_value(exceptions) == before + 1
  end

  test "counts snapshot refreshes by result, without a tenant tag" do
    tenant_id = random_string()
    refreshes = "realtime_tenants_policy_eval_snapshot_refresh_total"
    ok_before = metric_value(refreshes, result: "ok")
    error_before = metric_value(refreshes, result: "error")

    :telemetry.execute([:realtime, :tenants, :policy_eval, :snapshot_refresh], %{count: 1}, %{
      tenant: tenant_id,
      result: :ok
    })

    :telemetry.execute([:realtime, :tenants, :policy_eval, :snapshot_refresh], %{count: 1}, %{
      tenant: tenant_id,
      result: :error
    })

    assert_eventually metric_value(refreshes, result: "ok") == ok_before + 1
    assert_eventually metric_value(refreshes, result: "error") == error_before + 1
    refute PromEx.get_metrics(MetricsTest) |> IO.iodata_to_binary() =~ tenant_id
  end

  test "records snapshot load latency, without a tenant tag" do
    tenant_id = random_string()
    loads = "realtime_tenants_policy_eval_snapshot_load_count"
    before = metric_value(loads)

    :telemetry.execute([:realtime, :tenants, :policy_eval_snapshot_load], %{latency: 12}, %{tenant: tenant_id})

    assert_eventually metric_value(loads) == before + 1
    refute PromEx.get_metrics(MetricsTest) |> IO.iodata_to_binary() =~ tenant_id
  end
end
