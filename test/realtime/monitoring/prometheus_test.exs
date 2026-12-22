# Based on https://github.com/rkallos/peep/blob/708546ed069aebdf78ac1f581130332bd2e8b5b1/test/prometheus_test.exs
defmodule Realtime.Monitoring.PrometheusTest do
  use ExUnit.Case, async: true

  alias Realtime.Monitoring.Prometheus
  alias Telemetry.Metrics

  defmodule StorageCounter do
    @moduledoc false
    use Agent

    def start() do
      Agent.start(fn -> 0 end, name: __MODULE__)
    end

    # Prefixed: peep's shared storage suite names its Peep instances
    # `System.unique_integer([:positive]) |> to_string() |> String.to_atom()`, which collides
    # with a bare counter (:"1", :"2", ...) when both suites run async in the same VM.
    def fresh_id() do
      Agent.get_and_update(__MODULE__, fn i -> {:"prometheus_test_#{i}", i + 1} end)
    end
  end

  # Test struct that doesn't implement String.Chars
  defmodule TestError do
    defstruct [:reason, :code]
  end

  setup_all do
    StorageCounter.start()
    :ok
  end

  @impls [
    :default,
    :striped,
    {Realtime.Monitoring.Peep.PartitionedTables, [tables: 4, routing_tag: :tenant]}
  ]

  for impl <- @impls do
    # Since peep 4.4.0 global tags are merged in `Peep.get_all_metrics/1` rather than at
    # write time, so they only reach the exporter on the read path.
    describe "#{inspect(impl)} - global metadata" do
      test "is present in formatted output" do
        counter = Metrics.counter("prometheus.test.counter", description: "a counter")
        name = StorageCounter.fresh_id()

        opts = [
          name: name,
          metrics: [counter],
          storage: unquote(impl),
          global_tags: %{foo: :bar}
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, counter, 1, %{baz: "quux"})

        expected = [
          "# HELP prometheus_test_counter a counter",
          "# TYPE prometheus_test_counter counter",
          ~s(prometheus_test_counter{baz="quux",foo="bar"} 1)
        ]

        assert export(name) == lines_to_string(expected)
      end

      test "can be overridden by event metadata" do
        counter = Metrics.counter("prometheus.test.counter", description: "a counter")
        name = StorageCounter.fresh_id()

        opts = [
          name: name,
          metrics: [counter],
          storage: unquote(impl),
          global_tags: %{foo: :bar}
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, counter, 1, %{foo: 2137, baz: "quux"})

        expected = [
          "# HELP prometheus_test_counter a counter",
          "# TYPE prometheus_test_counter counter",
          ~s(prometheus_test_counter{baz="quux",foo="2137"} 1)
        ]

        assert export(name) == lines_to_string(expected)
      end
    end

    test "#{inspect(impl)} - counter formatting" do
      counter = Metrics.counter("prometheus.test.counter", description: "a counter")
      name = StorageCounter.fresh_id()

      opts = [
        name: name,
        metrics: [counter],
        storage: unquote(impl)
      ]

      {:ok, _pid} = Peep.start_link(opts)

      PeepHelper.insert_metric(name, counter, 1, %{foo: :bar, baz: "quux"})

      expected = [
        "# HELP prometheus_test_counter a counter",
        "# TYPE prometheus_test_counter counter",
        ~s(prometheus_test_counter{baz="quux",foo="bar"} 1)
      ]

      assert export(name) == lines_to_string(expected)
    end

    describe "#{inspect(impl)} - sum" do
      test "sum formatting" do
        name = StorageCounter.fresh_id()
        sum = Metrics.sum("prometheus.test.sum", description: "a sum")

        opts = [
          name: name,
          metrics: [sum],
          storage: unquote(impl)
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, sum, 5, %{foo: :bar, baz: "quux"})
        PeepHelper.insert_metric(name, sum, 3, %{foo: :bar, baz: "quux"})

        expected = [
          "# HELP prometheus_test_sum a sum",
          "# TYPE prometheus_test_sum counter",
          ~s(prometheus_test_sum{baz="quux",foo="bar"} 8)
        ]

        assert export(name) == lines_to_string(expected)
      end

      test "custom type" do
        name = StorageCounter.fresh_id()

        sum =
          Metrics.sum("prometheus.test.sum",
            description: "a sum",
            reporter_options: [prometheus_type: "gauge"]
          )

        opts = [
          name: name,
          metrics: [sum],
          storage: unquote(impl)
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, sum, 5, %{foo: :bar, baz: "quux"})
        PeepHelper.insert_metric(name, sum, 3, %{foo: :bar, baz: "quux"})

        expected = [
          "# HELP prometheus_test_sum a sum",
          "# TYPE prometheus_test_sum gauge",
          ~s(prometheus_test_sum{baz="quux",foo="bar"} 8)
        ]

        assert export(name) == lines_to_string(expected)
      end
    end

    describe "#{inspect(impl)} - last_value" do
      test "formatting" do
        name = StorageCounter.fresh_id()
        last_value = Metrics.last_value("prometheus.test.gauge", description: "a last_value")

        opts = [
          name: name,
          metrics: [last_value],
          storage: unquote(impl)
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, last_value, 5, %{blee: :bloo, flee: "floo"})

        expected = [
          "# HELP prometheus_test_gauge a last_value",
          "# TYPE prometheus_test_gauge gauge",
          ~s(prometheus_test_gauge{blee="bloo",flee="floo"} 5)
        ]

        assert export(name) == lines_to_string(expected)
      end

      test "custom type" do
        name = StorageCounter.fresh_id()

        last_value =
          Metrics.last_value("prometheus.test.gauge",
            description: "a last_value",
            reporter_options: [prometheus_type: :sum]
          )

        opts = [
          name: name,
          metrics: [last_value],
          storage: unquote(impl)
        ]

        {:ok, _pid} = Peep.start_link(opts)

        PeepHelper.insert_metric(name, last_value, 5, %{blee: :bloo, flee: "floo"})

        expected = [
          "# HELP prometheus_test_gauge a last_value",
          "# TYPE prometheus_test_gauge sum",
          ~s(prometheus_test_gauge{blee="bloo",flee="floo"} 5)
        ]

        assert export(name) == lines_to_string(expected)
      end
    end

    test "#{inspect(impl)} - dist formatting" do
      name = StorageCounter.fresh_id()

      dist =
        Metrics.distribution("prometheus.test.distribution",
          description: "a distribution",
          reporter_options: [max_value: 1000]
        )

      opts = [
        name: name,
        metrics: [dist],
        storage: unquote(impl)
      ]

      {:ok, _pid} = Peep.start_link(opts)

      expected = []
      assert export(name) == lines_to_string(expected)

      PeepHelper.insert_metric(name, dist, 1, %{glee: :gloo})

      expected = [
        "# HELP prometheus_test_distribution a distribution",
        "# TYPE prometheus_test_distribution histogram",
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.2222222222222223"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.4938271604938274"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.825788751714678"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="2.231519585429051"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="2.7274128266355073"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="3.3335045658878424"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="4.074283358307364"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="4.979679660153445"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="6.086275140187544"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="7.438780726895887"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="9.09184311065053"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="11.112252690795092"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="13.581642177638448"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="16.599784883780327"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="20.288625969064846"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="24.797209517745923"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="30.307700521689465"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="37.042745082064904"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="45.274466211412665"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="55.335458702837705"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="67.63222730346831"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="82.6616111486835"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="101.03085807061318"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="123.48215986408277"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="150.92263983387897"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="184.46100424140764"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="225.45233851727602"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="275.5528581877818"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="336.7868266739556"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="411.62834371261243"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="503.1013089820819"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="614.901599866989"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="751.5463998374311"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="918.5567109124158"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1122.6804244485083"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="+Inf"} 1),
        ~s(prometheus_test_distribution_sum{glee="gloo"} 1),
        ~s(prometheus_test_distribution_count{glee="gloo"} 1)
      ]

      assert export(name) == lines_to_string(expected)

      for i <- 2..2000 do
        PeepHelper.insert_metric(name, dist, i, %{glee: :gloo})
      end

      expected = [
        "# HELP prometheus_test_distribution a distribution",
        "# TYPE prometheus_test_distribution histogram",
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.2222222222222223"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.4938271604938274"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.825788751714678"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="2.231519585429051"} 2),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="2.7274128266355073"} 2),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="3.3335045658878424"} 3),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="4.074283358307364"} 4),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="4.979679660153445"} 4),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="6.086275140187544"} 6),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="7.438780726895887"} 7),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="9.09184311065053"} 9),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="11.112252690795092"} 11),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="13.581642177638448"} 13),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="16.599784883780327"} 16),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="20.288625969064846"} 20),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="24.797209517745923"} 24),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="30.307700521689465"} 30),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="37.042745082064904"} 37),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="45.274466211412665"} 45),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="55.335458702837705"} 55),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="67.63222730346831"} 67),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="82.6616111486835"} 82),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="101.03085807061318"} 101),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="123.48215986408277"} 123),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="150.92263983387897"} 150),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="184.46100424140764"} 184),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="225.45233851727602"} 225),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="275.5528581877818"} 275),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="336.7868266739556"} 336),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="411.62834371261243"} 411),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="503.1013089820819"} 503),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="614.901599866989"} 614),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="751.5463998374311"} 751),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="918.5567109124158"} 918),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1122.6804244485083"} 1122),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="+Inf"} 2000),
        ~s(prometheus_test_distribution_sum{glee="gloo"} 2001000),
        ~s(prometheus_test_distribution_count{glee="gloo"} 2000)
      ]

      assert export(name) == lines_to_string(expected)
    end

    test "#{inspect(impl)} - dist formatting pow10" do
      name = StorageCounter.fresh_id()

      dist =
        Metrics.distribution("prometheus.test.distribution",
          description: "a distribution",
          reporter_options: [
            max_value: 1000,
            peep_bucket_calculator: Peep.Buckets.PowersOfTen
          ]
        )

      opts = [
        name: name,
        metrics: [dist],
        storage: unquote(impl)
      ]

      {:ok, _pid} = Peep.start_link(opts)

      expected = []
      assert export(name) == lines_to_string(expected)

      PeepHelper.insert_metric(name, dist, 1, %{glee: :gloo})

      expected = [
        "# HELP prometheus_test_distribution a distribution",
        "# TYPE prometheus_test_distribution histogram",
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="10.0"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="100.0"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e3"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e4"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e5"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e6"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e7"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e8"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e9"} 1),
        ~s(prometheus_test_distribution_bucket{glee="gloo",le="+Inf"} 1),
        ~s(prometheus_test_distribution_sum{glee="gloo"} 1),
        ~s(prometheus_test_distribution_count{glee="gloo"} 1)
      ]

      assert export(name) == lines_to_string(expected)

      f = fn ->
        for i <- 1..2000 do
          PeepHelper.insert_metric(name, dist, i, %{glee: :gloo})
        end
      end

      1..20 |> Enum.map(fn _ -> Task.async(f) end) |> Task.await_many()

      expected =
        [
          "# HELP prometheus_test_distribution a distribution",
          "# TYPE prometheus_test_distribution histogram",
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="10.0"} 181),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="100.0"} 1981),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e3"} 19981),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e4"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e5"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e6"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e7"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e8"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="1.0e9"} 40001),
          ~s(prometheus_test_distribution_bucket{glee="gloo",le="+Inf"} 40001),
          ~s(prometheus_test_distribution_sum{glee="gloo"} 40020001),
          ~s(prometheus_test_distribution_count{glee="gloo"} 40001)
        ]

      assert export(name) == lines_to_string(expected)
    end

    test "#{inspect(impl)} - regression: label escaping" do
      name = StorageCounter.fresh_id()

      counter =
        Metrics.counter(
          "prometheus.test.counter",
          description: "a counter"
        )

      opts = [
        name: name,
        metrics: [counter],
        storage: unquote(impl)
      ]

      {:ok, _pid} = Peep.start_link(opts)

      PeepHelper.insert_metric(name, counter, 1, %{atom: "\"string\""})
      PeepHelper.insert_metric(name, counter, 1, %{"\"string\"" => :atom})
      PeepHelper.insert_metric(name, counter, 1, %{"\"string\"" => "\"string\""})
      PeepHelper.insert_metric(name, counter, 1, %{"string" => "string\n"})

      expected = [
        "# HELP prometheus_test_counter a counter",
        "# TYPE prometheus_test_counter counter",
        ~s(prometheus_test_counter{atom="\\\"string\\\""} 1),
        ~s(prometheus_test_counter{\"string\"="atom"} 1),
        ~s(prometheus_test_counter{\"string\"="\\\"string\\\""} 1),
        ~s(prometheus_test_counter{string="string\\n"} 1)
      ]

      assert export(name) == lines_to_string(expected)
    end

    test "#{inspect(impl)} - regression: handle structs without String.Chars" do
      name = StorageCounter.fresh_id()

      counter =
        Metrics.counter(
          "prometheus.test.counter",
          description: "a counter"
        )

      opts = [
        name: name,
        metrics: [counter],
        storage: unquote(impl)
      ]

      {:ok, _pid} = Peep.start_link(opts)

      # Create a struct that doesn't implement String.Chars
      error_struct = %TestError{reason: :tcp_closed, code: 1001}

      PeepHelper.insert_metric(name, counter, 1, %{error: error_struct})

      result = export(name)

      # Should not crash and should contain the inspected struct representation
      assert result =~ "prometheus_test_counter"
      assert result =~ "TestError"
      assert result =~ "tcp_closed"
    end
  end

  # The production path. With the tags already merged by Peep.get_all_metrics/1, export/1
  # must give the same text.
  defp export(name) do
    scraped = Prometheus.scrape(name) |> IO.iodata_to_binary()
    assert scraped == name |> Peep.get_all_metrics() |> Prometheus.export() |> IO.iodata_to_binary()
    scraped
  end

  defp lines_to_string(lines) do
    lines
    |> Enum.map(&[&1, ?\n])
    |> Enum.concat(["# EOF\n"])
    |> IO.iodata_to_binary()
  end
end
