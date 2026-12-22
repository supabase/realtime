defmodule Realtime.Monitoring.PrometheusPeepParityTest do
  # Realtime.Monitoring.Prometheus is a faster copy of Peep.Prometheus. These tests make
  # sure that both give the same series for the same data

  use ExUnit.Case, async: true

  require Peep.Persistent

  alias Realtime.Monitoring.Peep.PartitionedTables
  alias Realtime.Monitoring.Prometheus
  alias Telemetry.Metrics

  defmodule CustomBuckets do
    use Peep.Buckets.Custom, buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1_000]
  end

  defmodule NoStringChars do
    defstruct [:reason]
  end

  @storages [
    :default,
    :striped,
    {PartitionedTables, [tables: 4, routing_tag: :tenant]},
    {PartitionedTables, [tables: 1]}
  ]

  @global_tags %{region: "us-east-1", host: "10.0.0.1", id: "abc"}

  for storage <- @storages do
    describe "#{inspect(storage)}" do
      test "an empty Peep" do
        name = start_peep(unquote(Macro.escape(storage)), [Metrics.counter("parity.empty.count")])
        assert_same_series(name)
      end

      test "every metric type, with and without labels" do
        metrics = [
          Metrics.counter("parity.counter.count", description: "a counter", tags: [:tenant, :code]),
          Metrics.sum("parity.sum.total", description: "a sum", tags: [:tenant]),
          Metrics.sum("parity.gauge_sum.total", reporter_options: [prometheus_type: "gauge"], tags: [:tenant]),
          Metrics.last_value("parity.last.value", description: "a last value", tags: [:tenant]),
          Metrics.last_value("parity.last_counter.value", reporter_options: [prometheus_type: :counter]),
          Metrics.distribution("parity.exponential.ms", reporter_options: [max_value: 10_000], tags: [:tenant]),
          Metrics.distribution("parity.pow10.ms", reporter_options: [peep_bucket_calculator: Peep.Buckets.PowersOfTen]),
          Metrics.distribution("parity.custom.ms",
            reporter_options: [peep_bucket_calculator: CustomBuckets],
            tags: [:tenant, :code]
          )
        ]

        name = start_peep(unquote(Macro.escape(storage)), metrics, global_tags: @global_tags)

        for tenant <- ["t1", "t2", "t3"], code <- [1, 2] do
          tags = %{tenant: tenant, code: code}
          insert(name, metrics, 0, tags)
          insert(name, metrics, 7, tags)
          insert(name, metrics, 2_000_000, tags)
        end

        insert(name, metrics, 3, %{})
        assert_same_series(name)
      end

      test "more series than fit in a small map" do
        metrics = [
          Metrics.counter("parity.many.count", tags: [:tenant]),
          Metrics.last_value("parity.many.value", tags: [:tenant]),
          Metrics.distribution("parity.many.ms",
            reporter_options: [peep_bucket_calculator: CustomBuckets],
            tags: [:tenant]
          )
        ]

        name = start_peep(unquote(Macro.escape(storage)), metrics, global_tags: @global_tags)

        for i <- 1..300 do
          insert(name, metrics, rem(i * 37, 1_500), %{tenant: "tenant-#{i}"})
        end

        assert_same_series(name)
      end

      test "global tags lose to the tags of a series" do
        metrics = [Metrics.counter("parity.override.count", tags: [:region, :tenant])]
        name = start_peep(unquote(Macro.escape(storage)), metrics, global_tags: @global_tags)

        insert(name, metrics, 1, %{region: "eu-west-2", tenant: "t1"})
        insert(name, metrics, 1, %{tenant: "t2"})
        assert_same_series(name)
      end

      test "label values and descriptions that need escaping or inspecting" do
        metrics = [
          Metrics.counter("parity.escape.count", description: "back\\slash and\nnewline"),
          Metrics.distribution("parity.escape.ms", reporter_options: [peep_bucket_calculator: CustomBuckets])
        ]

        name = start_peep(unquote(Macro.escape(storage)), metrics, global_tags: @global_tags)

        for tags <- [
              %{quote: "\"quoted\""},
              %{"string key" => :atom_value},
              %{newline: "a\nb", backslash: "c\\d"},
              %{struct: %NoStringChars{reason: :closed}},
              %{tuple: {:a, 1}},
              %{nil_value: nil},
              %{unicode: "região ✓"},
              %{tenant: "t1", integer: 42}
            ] do
          insert(name, metrics, 12, tags)
        end

        assert_same_series(name)
      end

      test "the peep_export_conversion_factor reporter option" do
        metrics = [
          Metrics.sum("parity.factor_sum.total",
            reporter_options: [peep_export_conversion_factor: 1000],
            tags: [:tenant]
          ),
          Metrics.last_value("parity.factor_last.value", reporter_options: [peep_export_conversion_factor: 0.001]),
          Metrics.distribution("parity.factor.seconds",
            reporter_options: [peep_bucket_calculator: CustomBuckets, peep_export_conversion_factor: 0.001],
            tags: [:tenant]
          ),
          Metrics.distribution("parity.factor_exp.seconds",
            reporter_options: [max_value: 1_000, peep_export_conversion_factor: 1.0e-6]
          )
        ]

        name = start_peep(unquote(Macro.escape(storage)), metrics)

        for tenant <- ["t1", "t2"], value <- [0, 3, 700, 5_000] do
          insert(name, metrics, value, %{tenant: tenant})
        end

        assert_same_series(name)
      end

      test "the metric definitions of Realtime.PromEx and Realtime.TenantPromEx" do
        metrics = Enum.flat_map([Realtime.PromEx, Realtime.TenantPromEx], &live_metrics/1)
        assert length(metrics) > 0

        name = start_peep(unquote(Macro.escape(storage)), metrics, global_tags: @global_tags)

        for metric <- metrics, tenant <- ["t1", "t2"], value <- [0, 3, 120, 9_000, 3_000_000] do
          tags = Map.new(metric.tags, &{&1, if(&1 == :tenant, do: tenant, else: "#{&1}-#{rem(value, 2)}")})
          insert(name, [metric], value, tags)
        end

        assert_same_series(name)
      end
    end
  end

  test "scrape/1 of a Peep that is not running gives an empty export" do
    assert Prometheus.scrape(:not_a_running_peep) |> IO.iodata_to_binary() == "# EOF\n"
  end

  defp start_peep(storage, metrics, opts \\ []) do
    name = :"parity_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Peep, Keyword.merge([name: name, metrics: metrics, storage: storage], opts)},
      id: name
    )

    # Peep attaches telemetry handlers for the metric events. The live PromEx metrics use real
    # event names that other async tests emit, so remove them: the test writes with PeepHelper.
    for %{id: {Peep.EventHandler, ^name, _} = id} <- :telemetry.list_handlers([]),
        do: :telemetry.detach(id)

    name
  end

  defp insert(name, metrics, value, tags) do
    for metric <- metrics do
      value = if match?(%Metrics.LastValue{}, metric) and rem(value, 2) == 1, do: value / 4, else: value
      PeepHelper.insert_metric(name, metric, value, tags)
    end
  end

  # The metrics a running PromEx module registered with its Peep instance.
  defp live_metrics(prom_ex) do
    persistent = Peep.Persistent.fetch(prom_ex.__metrics_collector_name__())
    assert persistent, "#{inspect(prom_ex)} is not running"
    persistent |> Peep.Persistent.ids_to_metrics() |> Tuple.to_list()
  end

  defp assert_same_series(name) do
    ours = Prometheus.scrape(name) |> IO.iodata_to_binary()
    peep = name |> Peep.get_all_metrics() |> Peep.Prometheus.export() |> IO.iodata_to_binary()

    assert byte_size(ours) == byte_size(peep)
    assert canonical(ours) == canonical(peep)
  end

  # Metric blocks sorted by header. Inside a block the series are sorted; a series is one
  # sample line, or one histogram series from its first _bucket line to its _count line,
  # whose lines stay in order.
  defp canonical(text) do
    [eof | blocks] = text |> String.split("# HELP ") |> Enum.reverse()
    assert String.ends_with?(eof, "# EOF\n")

    last = String.replace_suffix(eof, "# EOF\n", "")

    [last | blocks]
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(fn block ->
      [help, type | samples] = String.split(block, "\n", trim: true)
      {help, type, type |> group_series(samples) |> Enum.sort()}
    end)
    |> Enum.sort()
  end

  # A histogram series ends with its _count line. Any other sample line is a series.
  defp group_series(type, samples) do
    if String.ends_with?(type, " histogram") do
      [name] = Regex.run(~r/^# TYPE (\S+) histogram$/, type, capture: :all_but_first)
      {series, []} = Enum.reduce(samples, {[], []}, &histogram_line(&1, &2, name <> "_count"))
      series
    else
      Enum.map(samples, &[&1])
    end
  end

  defp histogram_line(line, {series, current}, count_prefix) do
    current = [line | current]

    if String.starts_with?(line, count_prefix),
      do: {[Enum.reverse(current) | series], []},
      else: {series, current}
  end
end
