defmodule Realtime.Monitoring.TenantRegionLabelTest do
  use ExUnit.Case, async: true

  @collectors [Realtime.PromEx, Realtime.TenantPromEx]

  test "every metric with a tenant tag also has a tenant_region tag" do
    tenant_metrics =
      for collector <- @collectors,
          persistent = Peep.Persistent.fetch(collector.__metrics_collector_name__()),
          metric <- Tuple.to_list(Peep.Persistent.ids_to_metrics(persistent)),
          :tenant in metric.tags,
          do: metric

    assert tenant_metrics != []
    assert for(metric <- tenant_metrics, :tenant_region not in metric.tags, do: metric.name) == []
  end
end
