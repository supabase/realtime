defmodule Realtime.PromExTest do
  use ExUnit.Case, async: true
  doctest Realtime.PromEx
  alias Realtime.Nodes
  alias Realtime.PromEx
  alias RealtimeWeb.RequestMetrics

  describe "get_metrics/0" do
    test "builds metrics in prometheus format which includes host region and id" do
      metrics = PromEx.get_metrics() |> IO.iodata_to_binary()
      [_name, host] = node() |> Atom.to_string() |> String.split("@", parts: 2)
      id = Nodes.short_node_id_from_name(node())

      assert String.contains?(
               metrics,
               "# HELP beam_system_schedulers_online_info The number of scheduler threads that are online."
             )

      assert String.contains?(metrics, "# TYPE beam_system_schedulers_online_info gauge")

      assert String.contains?(
               metrics,
               "beam_system_schedulers_online_info{host=\"#{host}\",id=\"#{id}\",region=\"us-east-1\"}"
             )
    end

    test "includes the client request counter" do
      RequestMetrics.record(:broadcast, :ws, "test-tenant", :success)

      metrics = PromEx.get_metrics() |> IO.iodata_to_binary()

      assert metrics =~ ~r/realtime_client_requests_total\{[^}]*outcome="success"[^}]*\} \d+/
    end

    test "exports distribution buckets with their le labels" do
      mechanism = "prom-ex-test-#{System.unique_integer([:positive])}"

      :telemetry.execute([:realtime, :rpc], %{latency: 3_000}, %{success: true, mechanism: mechanism})

      lines =
        PromEx.get_metrics()
        |> IO.iodata_to_binary()
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, ~s(mechanism="#{mechanism}")))

      buckets =
        for line <- lines,
            [_, le, value] <- [Regex.run(~r/^realtime_global_rpc_bucket\{.*le="([^"]+)"\} (\d+)$/, line)],
            do: {le, value}

      assert buckets == [{"10.0", "1"}, {"250.0", "1"}, {"5.0e3", "1"}, {"1.5e4", "1"}, {"+Inf", "1"}]
      assert Enum.any?(lines, &(&1 =~ ~r/^realtime_global_rpc_sum\{.*\} 3$/))
      assert Enum.any?(lines, &(&1 =~ ~r/^realtime_global_rpc_count\{.*\} 1$/))
    end
  end
end
