defmodule Realtime.TenantQuotaUpdateTest do
  use Realtime.DataCase, async: false
  use Mimic

  alias Realtime.Api
  alias Realtime.GenRpc
  alias Realtime.RateCounter
  alias Realtime.Tenants
  alias Realtime.Tenants.Cache

  setup :set_mimic_from_context

  test "applies the new database pool size before restarting the local error counter" do
    tenant = tenant_fixture()
    [extension] = tenant.extensions
    settings = Map.put(extension.settings, "db_pool", 10)
    extensions = [Map.from_struct(%{extension | settings: settings})]
    rate = Tenants.authorization_errors_per_second_rate(tenant)
    counter = RateCounterHelper.new!(rate)
    ref = Process.monitor(counter)
    on_exit(fn -> RateCounterHelper.stop(tenant.external_id) end)

    assert_eventually(Cachex.get(Cache, {:get_tenant_by_external_id, tenant.external_id}) == {:ok, tenant})
    assert {:ok, %{limit: %{value: 1}}} = RateCounter.get(rate)

    test = self()

    expect(GenRpc, :call, fn target, Cache, :update_cache, [updated], _opts when target == node() ->
      send(test, {:pending_update, self()})

      receive do
        :apply_update -> Cache.update_cache(updated)
      after
        2_000 -> flunk("Cache update was never released")
      end
    end)

    assert {:ok, updated} = Api.update_tenant_by_external_id(tenant.external_id, %{extensions: extensions})
    assert_receive {:pending_update, receiver}, 2_000
    assert Cache.get_tenant_by_external_id(tenant.external_id) == tenant
    refute_receive {:DOWN, ^ref, :process, ^counter, _}, 100

    send(receiver, :apply_update)
    assert_receive {:DOWN, ^ref, :process, ^counter, :normal}, 2_000
    assert_eventually(RateCounter.find(rate.id) == {:error, :not_found}, timeout: 2_000)

    cached = Cache.get_tenant_by_external_id(tenant.external_id)
    assert cached == updated
    assert {:ok, %{limit: %{value: 10}}} = RateCounter.get(Tenants.authorization_errors_per_second_rate(cached))
  end
end
