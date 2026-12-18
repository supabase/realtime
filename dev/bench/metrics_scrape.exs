# Benchmarks the Prometheus scrape of the tenant metrics.
#
# It fills a Peep instance that has the real metric definitions of Realtime.TenantPromEx
# and Realtime.Monitoring.Peep.PartitionedTables storage. Every tenant gets every series.
# Then it measures:
#
#   * `Prometheus.scrape/1`, the production path of Realtime.PromEx.Store.
#   * `Prometheus.export/1` on `Peep.get_all_metrics/1`, where Peep merges the global tags.
#   * `Peep.Prometheus.export/1` on `Peep.get_all_metrics/1`, Peep's own exporter.
#
# Run it with:
#
#     mix run --no-start dev/bench/metrics_scrape.exs
#
# TENANTS (default 2000) sets the number of tenants. TABLES (default: the number of
# online schedulers) sets the number of storage tables.

require Peep.Persistent

alias Realtime.Monitoring.Peep.PartitionedTables
alias Realtime.Monitoring.Prometheus
alias Telemetry.Metrics

{:ok, _} = Application.ensure_all_started(:telemetry)

tenants = String.to_integer(System.get_env("TENANTS", "2000"))
tables = String.to_integer(System.get_env("TABLES", Integer.to_string(System.schedulers_online())))
global_tags = %{region: "us-east-1", host: "10.0.12.34", id: "a1b2c3d4"}

# The metric definitions of the TenantPromEx plugins, as PromEx would register them.
metrics =
  for plugin <- Realtime.TenantPromEx.plugins(),
      plugin = with({module, _opts} <- plugin, do: module),
      Code.ensure_loaded!(plugin),
      fun <- [:event_metrics, :polling_metrics],
      function_exported?(plugin, fun, 1),
      group <- List.wrap(apply(plugin, fun, [[poll_rate: 5_000, otp_app: :realtime]])),
      metric <- group.metrics,
      do: metric

if metrics == [], do: raise("found no TenantPromEx metrics")

name = :metrics_scrape_bench

{:ok, _} =
  Peep.start_link(
    name: name,
    metrics: metrics,
    global_tags: global_tags,
    storage: {PartitionedTables, tables: tables, routing_tag: :tenant}
  )

Peep.Persistent.persistent(storage: {storage_mod, storage}, ids_to_metrics: ids_to_metrics) =
  Peep.Persistent.fetch(name)

ids = ids_to_metrics |> Tuple.to_list() |> Enum.with_index() |> Map.new()

# Writes straight into the storage, without telemetry events.
insert = fn metric, value, tags ->
  storage_mod.insert_metric(storage, Map.fetch!(ids, metric), metric, value, tags)
end

tenant_ids = Enum.map(1..tenants, &"tenant-#{&1}-#{:erlang.phash2(&1)}")

for metric <- metrics, tenant <- tenant_ids do
  # Two values for each tag other than the tenant, so some metrics have more series.
  other_tags =
    (metric.tags -- [:tenant])
    |> Enum.reduce([%{}], fn tag, acc ->
      values = if tag == :tenant_region, do: ["us-east-1"], else: ["a", "b"]
      for tags <- acc, value <- values, do: Map.put(tags, tag, value)
    end)

  for tags <- other_tags do
    tags = Map.put(tags, :tenant, tenant)

    case metric do
      %Metrics.Distribution{} -> for k <- 1..3, do: insert.(metric, :erlang.phash2({tags, k}, 20_000), tags)
      _ -> insert.(metric, 1 + :erlang.phash2(tags, 1_000), tags)
    end
  end
end

scrape = fn -> Prometheus.scrape(name) end

IO.puts(
  "tenants=#{tenants} tables=#{tables} metrics=#{length(metrics)} " <>
    "series=#{Peep.storage_size(name).size} bytes=#{byte_size(scrape.())}"
)

Benchee.run(
  %{
    "Prometheus.scrape" => scrape,
    "Peep.get_all_metrics |> Prometheus.export" => fn ->
      name |> Peep.get_all_metrics() |> Prometheus.export() |> IO.iodata_to_binary()
    end,
    "Peep.get_all_metrics |> Peep.Prometheus.export" => fn ->
      name |> Peep.get_all_metrics() |> Peep.Prometheus.export() |> IO.iodata_to_binary()
    end
  },
  warmup: 2,
  time: 10,
  memory_time: 1
)
