defmodule Realtime.Tenants.PolicyEvalEnforceTest do
  # Realtime.Tenants.PolicyEvalEnforce: policy_eval's answer is the answer, or :fallback for the whole call.
  # Everything runs in the caller's process, so telemetry events are in the mailbox when the call returns.
  #
  # :telemetry.attach is global and these event names are shared across every test in this file, so
  # under async: true each test uses its own unique tenant_id and pins it (`tenant: ^tenant_id`) in every
  # telemetry pattern below.
  #
  # See `Realtime.Tenants.PolicyEvalEnforceParityTest` for a test against the created SQL scenarios.
  use RealtimeWeb.ConnCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  setup :set_mimic_from_context

  alias Realtime.Database
  alias Realtime.FeatureFlags
  alias Realtime.RateCounter
  alias Realtime.Tenants.Authorization
  alias Realtime.Tenants.Authorization.Policies
  alias Realtime.Tenants.PolicyEvalCache
  alias Realtime.Tenants.PolicyEvalEnforce
  alias Realtime.Tenants.PolicyEvalEnv
  alias Realtime.Tenants.PolicyEvalLoader
  alias Realtime.Tenants.PolicyEvalProfile

  @flag "policy_eval_enforce"
  @read [:realtime, :tenants, :policy_eval, :enforce, :read]
  @write [:realtime, :tenants, :policy_eval, :enforce, :write]

  defp unique_tenant_id, do: "tenant_#{System.unique_integer([:positive])}"

  defp context(opts) do
    Authorization.build_authorization_params(%{
      tenant_id: Keyword.fetch!(opts, :tenant_id),
      topic: Keyword.get(opts, :topic, "room:1"),
      headers: [],
      claims: Keyword.get(opts, :claims, %{"role" => "authenticated"}),
      role: Keyword.get(opts, :role, "authenticated"),
      sub: Keyword.get(opts, :sub)
    })
  end

  # Decides :allow for both reads and writes by "anon" and "authenticated".
  defp always_allow_snapshot do
    privileges = %{bypass_rls: false, select: true, insert: true}

    PolicyEval.Snapshot.new(
      %{
        rls_enabled: true,
        rls_forced: false,
        roles: %{"anon" => privileges, "authenticated" => privileges},
        policies: [
          %{name: "p", cmd: "*", permissive: true, roles: ["anon", "authenticated"], qual: "true", with_check: nil}
        ]
      },
      PolicyEvalProfile.profile()
    )
  end

  # No policies: decides :deny for everything "authenticated" does.
  defp always_deny_snapshot do
    PolicyEval.Snapshot.new(
      %{
        rls_enabled: true,
        rls_forced: false,
        roles: %{"authenticated" => %{bypass_rls: false, select: true, insert: true}},
        policies: []
      },
      PolicyEvalProfile.profile()
    )
  end

  # Allows the broadcast extension only, so a read of both is decided: broadcast allowed, presence denied.
  defp broadcast_only_snapshot do
    privileges = %{bypass_rls: false, select: true, insert: true}

    PolicyEval.Snapshot.new(
      %{
        rls_enabled: true,
        rls_forced: false,
        roles: %{"authenticated" => privileges},
        policies: [
          %{
            name: "p",
            cmd: "*",
            permissive: true,
            roles: ["authenticated"],
            qual: "(extension = 'broadcast'::text)",
            with_check: "(extension = 'broadcast'::text)"
          }
        ]
      },
      PolicyEvalProfile.profile()
    )
  end

  defp cached(snapshot), do: PolicyEvalCache.Entry.new(snapshot, :ttl, PolicyEvalCache.Entry.now())

  defp flag_on(tenant_id), do: expect(FeatureFlags, :enabled?, fn @flag, ^tenant_id -> true end)

  defp cache_returns(entry_or_error) do
    expect(PolicyEvalCache, :fetch, fn :fake_conn, _tenant_id, _opts -> entry_or_error end)
  end

  defp attach_all(operation_event) do
    ref = make_ref()
    test_pid = self()

    events = [
      operation_event,
      operation_event ++ [:call],
      operation_event ++ [:timing],
      operation_event ++ [:exception]
    ]

    :telemetry.attach_many(
      {__MODULE__, ref},
      events,
      fn event, measurements, metadata, _config -> send(test_pid, {:telemetry, ref, event, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
    ref
  end

  describe "read/4" do
    test "flag off: falls back at once, the cache is never touched and nothing is emitted" do
      tenant_id = unique_tenant_id()
      expect(FeatureFlags, :enabled?, fn @flag, ^tenant_id -> false end)
      reject(&PolicyEvalCache.fetch/3)
      reject(&PolicyEvalCache.cached/1)
      ref = attach_all(@read)

      assert :fallback = PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :presence])

      refute_received {:telemetry, ^ref, _event, _measurements, %{tenant: ^tenant_id}}
    end

    test "allow: every extension decided, in order, with the events" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_allow_snapshot())})
      ref = attach_all(@read)

      assert {:ok, [broadcast: true, presence: true]} =
               PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :presence])

      for extension <- [:broadcast, :presence] do
        assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: ^extension} = metadata}
        assert metadata.outcome == :allow
        assert metadata.reason == :none
        assert metadata.role == "authenticated"
      end

      assert_received {:telemetry, ^ref, [_, _, _, _, :read, :call], %{count: 1}, %{tenant: ^tenant_id} = call}
      assert call.result == :decided
      assert_received {:telemetry, ^ref, [_, _, _, _, :read, :timing], timing, %{tenant: ^tenant_id}}
      assert is_integer(timing.enforce_duration)
    end

    # A call waits for its snapshot, so the load on a miss queues for a connection
    test "fetches the snapshot with queue: true" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      test_pid = self()

      expect(PolicyEvalCache, :fetch, fn :fake_conn, ^tenant_id, opts ->
        send(test_pid, {:fetch_opts, opts})
        {:ok, cached(always_allow_snapshot())}
      end)

      assert {:ok, [broadcast: true]} = PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast])
      assert_received {:fetch_opts, [queue: true]}
    end

    test "deny and allow in one call are both decisions" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(broadcast_only_snapshot())})
      ref = attach_all(@read)

      assert {:ok, [broadcast: true, presence: false]} =
               PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :presence])

      assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: :broadcast, outcome: :allow}}
      assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: :presence, outcome: :deny}}
    end

    test "one extension falling back makes the whole call fall back, every outcome still reported" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_allow_snapshot())})
      ref = attach_all(@read)

      # An extension the env can't be built for is a fallback of its own, the other one is decided.
      assert :fallback = PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :unknown])

      assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: :broadcast, outcome: :allow}}

      assert_received {:telemetry, ^ref, @read, _,
                       %{tenant: ^tenant_id, extension: :unknown, outcome: :fallback, reason: :other}}

      assert_received {:telemetry, ^ref, [_, _, _, _, :read, :call], _, %{tenant: ^tenant_id, result: :fallback}}
      assert_received {:telemetry, ^ref, [_, _, _, _, :read, :timing], _, %{tenant: ^tenant_id}}
    end

    test "a role policy_eval doesn't decide for falls back with the reason's category" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_allow_snapshot())})
      ref = attach_all(@read)

      ctx = context(tenant_id: tenant_id, role: "postgres", claims: %{"role" => "postgres"})
      assert :fallback = PolicyEvalEnforce.read(:fake_conn, ctx, [:broadcast])

      assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id} = metadata}
      assert %{outcome: :fallback, reason: :role, role: "postgres"} = metadata
    end

    test "no snapshot: falls back, every extension is :unavailable" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:error, :boom})
      ref = attach_all(@read)

      assert :fallback = PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :presence])

      for extension <- [:broadcast, :presence] do
        assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: ^extension} = metadata}
        assert metadata.outcome == :unavailable
        assert metadata.reason == :none
        assert metadata.role == PolicyEvalProfile.profile() |> PolicyEval.Profile.reported_role("authenticated")
      end
    end

    test "cached_only: decides with the snapshot the cache holds, and loads nothing" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      reject(&PolicyEvalCache.fetch/3)
      expect(PolicyEvalCache, :cached, fn ^tenant_id -> {:ok, cached(always_allow_snapshot())} end)

      assert {:ok, [broadcast: true]} =
               PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast], cached_only: true)
    end

    test "cached_only without a cached snapshot: falls back, the extension is :unavailable" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      reject(&PolicyEvalCache.fetch/3)
      ref = attach_all(@read)

      # Nothing is cached for this tenant
      assert :fallback =
               PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast], cached_only: true)

      assert_received {:telemetry, ^ref, @read, _, %{tenant: ^tenant_id, extension: :broadcast, outcome: :unavailable}}
    end

    test "deciding raises: falls back, logs the tenant id and only the exception's module" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_allow_snapshot())})
      expect(PolicyEvalEnv, :build, fn _context, _extension -> raise "policy content" end)
      ref = attach_all(@read)

      log =
        capture_log(fn ->
          assert :fallback = PolicyEvalEnforce.read(:fake_conn, context(tenant_id: tenant_id), [:broadcast])
        end)

      assert_received {:telemetry, ^ref, [_, _, _, _, :read, :exception], _,
                       %{tenant: ^tenant_id, reason: %RuntimeError{}}}

      assert log =~ "PolicyEvalEnforceException"
      assert log =~ ~s(tenant_id: "#{tenant_id}")
      assert log =~ "RuntimeError"
      refute log =~ "policy content"

      for line <- log |> String.split("\n") |> Enum.filter(&(&1 =~ "PolicyEvalEnforceException")) do
        refute line =~ "project="
        refute line =~ "external_id="
        refute line =~ "tenant_id="
      end
    end
  end

  describe "write/4" do
    test "flag off: falls back at once" do
      tenant_id = unique_tenant_id()
      expect(FeatureFlags, :enabled?, fn @flag, ^tenant_id -> false end)
      reject(&PolicyEvalCache.fetch/3)
      reject(&PolicyEvalCache.cached/1)

      assert :fallback = PolicyEvalEnforce.write(:fake_conn, context(tenant_id: tenant_id), [:broadcast])
    end

    test "allow, including :persistence" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_allow_snapshot())})
      ref = attach_all(@write)

      assert {:ok, [broadcast: true, persistence: true]} =
               PolicyEvalEnforce.write(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :persistence])

      assert_received {:telemetry, ^ref, @write, _, %{tenant: ^tenant_id, extension: :persistence, outcome: :allow}}
      assert_received {:telemetry, ^ref, [_, _, _, _, :write, :call], _, %{tenant: ^tenant_id, result: :decided}}
      assert_received {:telemetry, ^ref, [_, _, _, _, :write, :timing], _, %{tenant: ^tenant_id}}
    end

    test "deny" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:ok, cached(always_deny_snapshot())})
      ref = attach_all(@write)

      assert {:ok, [broadcast: false, persistence: false]} =
               PolicyEvalEnforce.write(:fake_conn, context(tenant_id: tenant_id), [:broadcast, :persistence])

      assert_received {:telemetry, ^ref, @write, _, %{tenant: ^tenant_id, extension: :broadcast, outcome: :deny}}
    end

    test "no snapshot: falls back" do
      tenant_id = unique_tenant_id()
      flag_on(tenant_id)
      cache_returns({:error, :boom})
      ref = attach_all(@write)

      assert :fallback = PolicyEvalEnforce.write(:fake_conn, context(tenant_id: tenant_id), [:broadcast])
      assert_received {:telemetry, ^ref, @write, _, %{tenant: ^tenant_id, outcome: :unavailable}}
    end
  end

  describe "called through `Authorization`, on a real tenant database" do
    setup [:checkout_tenant_and_connect]

    defp authorization_context(tenant, topic, sub) do
      Authorization.build_authorization_params(%{
        tenant_id: tenant.external_id,
        topic: topic,
        headers: [],
        claims: %{"role" => "authenticated", "sub" => sub},
        role: "authenticated",
        sub: sub
      })
    end

    defp enforce_flag(on?) do
      stub(FeatureFlags, :enabled?, fn
        @flag, _tenant_id -> on?
        _flag, _tenant_id -> false
      end)
    end

    defp install_policies(db_conn) do
      Enum.each(PolicyEvalPolicies.user_channel_policies(:plain), &Postgrex.query!(db_conn, &1, []))
    end

    defp feature_flag_off_and_on(fun) do
      enforce_flag(false)
      off = fun.()
      enforce_flag(true)
      on = fun.()
      {off, on}
    end

    # What Authorization sees while the tenant's rate limit for authorization errors is triggered
    defp rate_limit_triggered do
      stub(RateCounter, :get, fn %RateCounter.Args{id: id} ->
        {:ok, %RateCounter{id: id, limit: %{triggered: true}}}
      end)
    end

    # Neither a cache fetch, which loads on a miss and refreshes, nor a load, nor the real check
    defp reject_database do
      reject(&PolicyEvalCache.fetch/3)
      reject(&PolicyEvalLoader.load/2)
      reject(&PolicyEvalLoader.load/3)
      reject(&Database.query/5)
      reject(&Database.transaction/4)
    end

    test "returns the same policies with the feature flag on and off, for an allowed and a denied topic", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      install_policies(db_conn)
      sub = Ecto.UUID.generate()

      for topic <- ["user:#{sub}", "room:other"] do
        ctx = authorization_context(tenant, topic, sub)

        {off, on} = feature_flag_off_and_on(fn -> Authorization.get_read_authorizations(%Policies{}, db_conn, ctx) end)
        assert off == on
        assert {:ok, %Policies{}} = on

        {off, on} =
          feature_flag_off_and_on(fn ->
            Authorization.get_write_authorizations(%Policies{}, db_conn, ctx, [:broadcast, :persistence])
          end)

        assert off == on
        assert {:ok, %Policies{}} = on
      end

      ctx = authorization_context(tenant, "user:#{sub}", sub)
      enforce_flag(true)

      assert {:ok, %Policies{broadcast: %{read: true}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, ctx)

      denied = authorization_context(tenant, "room:other", sub)

      assert {:ok, %Policies{broadcast: %{read: false}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, denied)
    end

    test "a decided call runs no database check", %{db_conn: db_conn, tenant: tenant} do
      install_policies(db_conn)
      sub = Ecto.UUID.generate()
      ctx = authorization_context(tenant, "user:#{sub}", sub)
      tenant_id = tenant.external_id
      enforce_flag(true)

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      # Only the query to realtime.authorize emits these two events, a decision by policy_eval doesn't
      :telemetry.attach_many(
        handler_id,
        [[:realtime, :tenants, :read_authorization_check], [:realtime, :tenants, :write_authorization_check]],
        fn event, _measurements, metadata, _config -> send(test_pid, {:database_check, event, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # The first call loads the snapshot, which is no authorization check.
      assert {:ok, %Policies{broadcast: %{read: true}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, ctx)

      # The policies allow broadcast and presence only, so persisting is decided as denied
      assert {:ok, %Policies{broadcast: %{write: true, persist: false}}} =
               Authorization.get_write_authorizations(%Policies{}, db_conn, ctx, [:broadcast, :persistence])

      refute_received {:database_check, _event, %{tenant: ^tenant_id}}
    end

    test "falls back to the real check where policy_eval can't decide, as if the flag was off", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      install_policies(db_conn)

      Postgrex.query!(
        db_conn,
        """
        CREATE POLICY "exists" ON realtime.messages FOR SELECT TO authenticated
        USING (EXISTS (SELECT 1))
        """,
        []
      )

      sub = Ecto.UUID.generate()
      ctx = authorization_context(tenant, "user:#{sub}", sub)
      tenant_id = tenant.external_id

      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:realtime, :tenants, :read_authorization_check],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:database_check, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {off, on} = feature_flag_off_and_on(fn -> Authorization.get_read_authorizations(%Policies{}, db_conn, ctx) end)

      assert off == on
      assert {:ok, %Policies{broadcast: %{read: true}}} = on
      # Once per call: the real check ran in both
      assert_received {:database_check, %{tenant: ^tenant_id}}
      assert_received {:database_check, %{tenant: ^tenant_id}}
    end

    # The real check inserts probe rows, a decision doesn't touch the table.
    test "a missing messages partition fails the real check and not a decided one", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      install_policies(db_conn)
      sub = Ecto.UUID.generate()
      ctx = authorization_context(tenant, "user:#{sub}", sub)

      %{rows: partitions} =
        Postgrex.query!(
          db_conn,
          "SELECT inhrelid::regclass::text FROM pg_inherits WHERE inhparent = 'realtime.messages'::regclass",
          []
        )

      for [partition] <- partitions, do: Postgrex.query!(db_conn, "DROP TABLE #{partition}", [])

      {off, on} =
        feature_flag_off_and_on(fn -> Authorization.get_write_authorizations(%Policies{}, db_conn, ctx, :broadcast) end)

      assert {:error, :missing_partition} = off
      assert {:ok, %Policies{broadcast: %{write: true}}} = on
    end

    test "while the rate limit is triggered, a cached snapshot still answers and the database isn't asked", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      install_policies(db_conn)
      sub = Ecto.UUID.generate()
      ctx = authorization_context(tenant, "user:#{sub}", sub)
      denied = authorization_context(tenant, "room:other", sub)
      enforce_flag(true)

      # This call loads the snapshot. The ones below find it in the cache.
      assert {:ok, %Policies{broadcast: %{read: true}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, ctx)

      rate_limit_triggered()
      reject_database()

      assert {:ok, %Policies{broadcast: %{read: true}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, ctx)

      assert {:ok, %Policies{broadcast: %{read: false}}} =
               Authorization.get_read_authorizations(%Policies{}, db_conn, denied)

      assert {:ok, %Policies{broadcast: %{write: true, persist: false}}} =
               Authorization.get_write_authorizations(%Policies{}, db_conn, ctx, [:broadcast, :persistence])
    end

    test "while the rate limit is triggered, a call that enforce can't answer is refused as without enforce", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      sub = Ecto.UUID.generate()
      ctx = authorization_context(tenant, "user:#{sub}", sub)
      rate_limit_triggered()
      reject_database()

      # No snapshot is cached, and none is loaded
      {off, on} = feature_flag_off_and_on(fn -> Authorization.get_read_authorizations(%Policies{}, db_conn, ctx) end)
      assert {:error, :increase_connection_pool} = off
      assert {:error, :increase_connection_pool} = on

      {off, on} =
        feature_flag_off_and_on(fn -> Authorization.get_write_authorizations(%Policies{}, db_conn, ctx, :broadcast) end)

      assert {:error, :increase_connection_pool} = off
      assert {:error, :increase_connection_pool} = on
    end
  end
end
