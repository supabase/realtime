defmodule Realtime.Tenants.PolicyEvalCacheTest do
  # The per-tenant, per-node cache around Realtime.Tenants.PolicyEvalLoader.
  use RealtimeWeb.ConnCase, async: true
  use Mimic

  setup :set_mimic_from_context

  alias Realtime.Tenants.PolicyEvalCache
  alias Realtime.Tenants.PolicyEvalCache.Entry
  alias Realtime.Tenants.PolicyEvalLoader
  alias Realtime.Tenants.PolicyEvalProfile

  setup [:checkout_tenant_and_connect]

  defp unique_tenant_id, do: "tenant_#{System.unique_integer([:positive])}"

  # Two snapshots that differ, to tell the cached one from the reloaded one.
  defp old_and_new_snapshots do
    profile = PolicyEvalProfile.profile()
    old = PolicyEval.Snapshot.new(%{rls_enabled: true, rls_forced: false, roles: %{}, policies: []}, profile)
    new = PolicyEval.Snapshot.new(%{rls_enabled: false, rls_forced: false, roles: %{}, policies: []}, profile)
    {old, new}
  end

  # The three limits as configured, minutes and seconds. A test makes an entry old through its
  # loaded_at instead of waiting for a limit to pass.
  defp limits do
    Map.new([:refresh_after, :max_age, :retry_after], fn name ->
      {name, Application.fetch_env!(:realtime, :"policy_eval_snapshot_#{name}")}
    end)
  end

  # Puts an entry that was loaded `age_ms` ago into the cache, with the expiry the cache gives it.
  defp put_entry(tenant_id, snapshot, age_ms, load_reason \\ :ttl) do
    max_age = Application.fetch_env!(:realtime, :policy_eval_snapshot_max_age)
    entry = Entry.new(snapshot, load_reason, Entry.now() - age_ms)
    {:ok, true} = Cachex.put(PolicyEvalCache, tenant_id, entry, expire: max(max_age - age_ms, 1))
    entry
  end

  # Sends the test a message per background refresh of the tenant, once it is done.
  defp attach_refresh(tenant_id) do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:realtime, :tenants, :policy_eval, :snapshot_refresh],
      fn _event, measurements, metadata, _config ->
        if metadata.tenant == tenant_id, do: send(test_pid, {:snapshot_refresh, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp ttl(key) do
    {:ok, ttl} = Cachex.ttl(PolicyEvalCache, key)
    ttl
  end

  # Stands in for an expiry that has passed: to every reader an expired key is a missing key. That a
  # key has the right expiry is asserted through its ttl.
  defp drop_as_expired(key), do: {:ok, true} = Cachex.del(PolicyEvalCache, key)

  describe "fetch/2" do
    test "returns the same snapshot the loader would, on a real tenant database", %{
      db_conn: db_conn,
      tenant: tenant
    } do
      Enum.each(PolicyEvalPolicies.user_channel_policies(:plain), &Postgrex.query!(db_conn, &1, []))

      assert {:ok, loaded} = PolicyEvalLoader.load(db_conn, tenant.external_id)
      assert {:ok, cached} = PolicyEvalCache.fetch(db_conn, tenant.external_id)

      assert cached.snapshot == loaded
    end

    test "only loads once across repeated fetches for the same tenant" do
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, old} end)

      assert {:ok, %Entry{snapshot: ^old, load_reason: :ttl} = entry} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert {:ok, ^entry} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert {:ok, ^entry} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end

    test "a fresh entry loads nothing and claims no refresh" do
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()
      attach_refresh(tenant_id)
      fresh = put_entry(tenant_id, old, 0)
      reject(&PolicyEvalLoader.load/2)

      for _ <- 1..3, do: assert({:ok, ^fresh} = PolicyEvalCache.fetch(:fake_conn, tenant_id))

      # The claim is taken by the caller itself, so its absence means no refresh was started.
      assert {:ok, nil} = Cachex.get(PolicyEvalCache, {:refresh, tenant_id, fresh.id})
      refute_received {:snapshot_refresh, _measurements, _metadata}
    end

    test "an entry past refresh_after is answered at once and refreshed once for all its callers" do
      %{refresh_after: refresh_after, max_age: max_age} = limits()
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      attach_refresh(tenant_id)
      stale = put_entry(tenant_id, old, refresh_after + 1)
      test_pid = self()

      # Holds the refresh back until every caller has its answer to avoid a race condition.
      # A caller that fetches after the refresh rightly gets the new entry.
      # Notably, it's only called once despite us having 5 callers.
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id ->
        send(test_pid, {:refresh_load, self()})

        receive do
          :finish_load -> {:ok, new}
        end
      end)

      tasks = for _ <- 1..5, do: Task.async(fn -> PolicyEvalCache.fetch(:fake_conn, tenant_id) end)
      assert Task.await_many(tasks) == List.duplicate({:ok, stale}, 5)

      assert_receive {:refresh_load, refresher}, 2000
      send(refresher, :finish_load)
      assert_receive {:snapshot_refresh, %{count: 1}, %{tenant: ^tenant_id, result: :ok}}, 2000
      refute_received {:refresh_load, _refresher}

      assert {:ok, %Entry{snapshot: ^new, load_reason: :ttl} = fresh} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert fresh.id != stale.id
      refute_received {:snapshot_refresh, _measurements, _metadata}

      # The refreshed entry has an expiry of its own, counted from its load
      assert ttl(tenant_id) in 1..max_age
      assert ttl(tenant_id) > max_age - 10_000
    end

    test "a failed refresh keeps the old entry and isn't retried before retry_after" do
      %{refresh_after: refresh_after, retry_after: retry_after} = limits()
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      attach_refresh(tenant_id)
      stale = put_entry(tenant_id, old, refresh_after + 1)
      claim = {:refresh, tenant_id, stale.id}

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:error, :boom} end)
      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert_receive {:snapshot_refresh, %{count: 1}, %{tenant: ^tenant_id, result: :error}}, 2000

      # The claim expires after retry_after and is still taken, so the second caller starts nothing.
      assert ttl(claim) in 1..retry_after
      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      refute_received {:snapshot_refresh, _measurements, _metadata}

      # Once the claim has expired, the next caller that sees the still-old entry refreshes again.
      drop_as_expired(claim)
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, new} end)
      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert_receive {:snapshot_refresh, %{count: 1}, %{tenant: ^tenant_id, result: :ok}}, 2000
      assert {:ok, %Entry{snapshot: ^new}} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end

    test "a refresh that raises keeps the old entry" do
      %{refresh_after: refresh_after} = limits()
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()
      attach_refresh(tenant_id)
      stale = put_entry(tenant_id, old, refresh_after + 1)

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> raise "boom" end)
      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert_receive {:snapshot_refresh, %{count: 1}, %{tenant: ^tenant_id, result: :error}}, 2000

      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end

    test "without an entry, never loaded or expired, concurrent callers share one load" do
      tenant_id = unique_tenant_id()
      {_old, new} = old_and_new_snapshots()
      attach_refresh(tenant_id)

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, new} end)

      tasks = for _ <- 1..5, do: Task.async(fn -> PolicyEvalCache.fetch(:fake_conn, tenant_id) end)

      [{:ok, first} | _] = results = Task.await_many(tasks)
      assert %Entry{snapshot: ^new, load_reason: :ttl} = first
      assert Enum.uniq(results) == [{:ok, first}]
      refute_received {:snapshot_refresh, _measurements, _metadata}
    end

    test "an entry is stored with an expiry of max_age and takes loaded_at from before its load" do
      %{max_age: max_age} = limits()
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()
      test_pid = self()

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id ->
        send(test_pid, {:loading, Entry.now()})
        {:ok, old}
      end)

      assert {:ok, %Entry{} = entry} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      assert_received {:loading, during_load}
      assert entry.loaded_at <= during_load
      assert ttl(tenant_id) in 1..max_age
      assert ttl(tenant_id) > max_age - 10_000
    end

    test "a failed load is cached as an error and returned to every caller until retry_after" do
      %{retry_after: retry_after} = limits()
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:error, :boom} end)

      assert {:error, :boom} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert ttl(tenant_id) in 1..retry_after
      # A second load would fail the expectation
      assert {:error, :boom} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert {:error, :boom} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      drop_as_expired(tenant_id)
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, old} end)
      assert {:ok, %Entry{snapshot: ^old, load_reason: :ttl}} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end

    test "concurrent callers share a failed load" do
      tenant_id = unique_tenant_id()

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:error, :boom} end)

      tasks = for _ <- 1..5, do: Task.async(fn -> PolicyEvalCache.fetch(:fake_conn, tenant_id) end)

      assert Task.await_many(tasks) == List.duplicate({:error, :boom}, 5)
    end
  end

  describe "fetch/3 with queue: true" do
    test "passes queue: true on to the loader on a miss" do
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id, [queue: true] -> {:ok, old} end)

      assert {:ok, %Entry{snapshot: ^old, load_reason: :ttl} = entry} =
               PolicyEvalCache.fetch(:fake_conn, tenant_id, queue: true)

      assert {:ok, ^entry} = PolicyEvalCache.fetch(:fake_conn, tenant_id, queue: true)
    end

    test "the background refresh doesn't queue" do
      %{refresh_after: refresh_after} = limits()
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      attach_refresh(tenant_id)
      stale = put_entry(tenant_id, old, refresh_after + 1)

      reject(&PolicyEvalLoader.load/3)
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, new} end)

      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id, queue: true)
      assert_receive {:snapshot_refresh, %{count: 1}, %{tenant: ^tenant_id, result: :ok}}, 2000
      assert {:ok, %Entry{snapshot: ^new}} = PolicyEvalCache.fetch(:fake_conn, tenant_id, queue: true)
    end
  end

  describe "cached/1" do
    test "returns the entry the cache holds, also past refresh_after, and starts no refresh" do
      %{refresh_after: refresh_after} = limits()
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()
      stale = put_entry(tenant_id, old, refresh_after + 1)

      assert {:ok, ^stale} = PolicyEvalCache.cached(tenant_id)
      # The claim is taken by the caller itself, so its absence means no refresh was started.
      assert {:ok, nil} = Cachex.get(PolicyEvalCache, {:refresh, tenant_id, stale.id})
    end

    test "without an entry it loads nothing" do
      tenant_id = unique_tenant_id()
      reject(&PolicyEvalLoader.load/2)
      reject(&PolicyEvalLoader.load/3)

      assert {:error, :not_cached} = PolicyEvalCache.cached(tenant_id)
      assert {:ok, nil} = Cachex.get(PolicyEvalCache, tenant_id)
    end

    test "a cached failed load is no entry" do
      tenant_id = unique_tenant_id()
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:error, :boom} end)
      assert {:error, :boom} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      assert {:error, :not_cached} = PolicyEvalCache.cached(tenant_id)
    end
  end

  describe "invalidate/1" do
    test "forces the next fetch to reload" do
      tenant_id = unique_tenant_id()
      {old, _new} = old_and_new_snapshots()

      expect(PolicyEvalLoader, :load, 2, fn :fake_conn, ^tenant_id -> {:ok, old} end)

      assert {:ok, %Entry{snapshot: ^old, load_reason: :ttl}} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
      assert :ok = PolicyEvalCache.invalidate(tenant_id)
      assert {:ok, %Entry{snapshot: ^old, load_reason: :ttl}} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end
  end

  describe "reload/3" do
    test "replaces the cached entry with a fresh :mismatch one" do
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:ok, old} end)
      assert {:ok, stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:ok, new} end)

      assert {:ok, %Entry{snapshot: ^new, load_reason: :mismatch} = fresh} =
               PolicyEvalCache.reload(:fake_conn, tenant_id, stale)

      assert {:ok, ^fresh} = PolicyEvalCache.fetch(:fake_conn, tenant_id)
    end

    test "the entry it stores carries the expiry and the start time of its load" do
      %{max_age: max_age} = limits()
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      test_pid = self()
      stale = put_entry(tenant_id, old, 0)

      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id ->
        send(test_pid, {:loading, Entry.now()})
        {:ok, new}
      end)

      assert {:ok, %Entry{snapshot: ^new, load_reason: :mismatch} = fresh} =
               PolicyEvalCache.reload(:fake_conn, tenant_id, stale)

      assert_received {:loading, during_load}
      assert fresh.loaded_at <= during_load
      # Both the tenant's entry and the shared result of this reload
      assert ttl(tenant_id) in 1..max_age
      assert ttl(tenant_id) > max_age - 10_000
      assert ttl({:reload, tenant_id, stale.id}) in 1..max_age
      assert ttl({:reload, tenant_id, stale.id}) > max_age - 10_000
    end

    test "callers with the same stale entry share one load" do
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:ok, old} end)
      assert {:ok, stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      # A second load would fail the expectation. Whether a caller waits on the running load or gets
      # the finished one is Cachex's business; one load is the guarantee.
      expect(PolicyEvalLoader, :load, 1, fn :fake_conn, ^tenant_id -> {:ok, new} end)

      tasks = for _ <- 1..5, do: Task.async(fn -> PolicyEvalCache.reload(:fake_conn, tenant_id, stale) end)

      [first | _] = results = Task.await_many(tasks)
      assert {:ok, %Entry{snapshot: ^new, load_reason: :mismatch}} = first
      assert Enum.uniq(results) == [first]

      assert PolicyEvalCache.reload(:fake_conn, tenant_id, stale) == first
    end

    test "a failed load replaces nothing and isn't cached" do
      tenant_id = unique_tenant_id()
      {old, new} = old_and_new_snapshots()
      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:ok, old} end)
      assert {:ok, stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:error, :boom} end)
      assert {:error, :boom} = PolicyEvalCache.reload(:fake_conn, tenant_id, stale)
      assert {:ok, ^stale} = PolicyEvalCache.fetch(:fake_conn, tenant_id)

      expect(PolicyEvalLoader, :load, fn :fake_conn, ^tenant_id -> {:ok, new} end)

      assert {:ok, %Entry{snapshot: ^new, load_reason: :mismatch}} =
               PolicyEvalCache.reload(:fake_conn, tenant_id, stale)
    end
  end
end
