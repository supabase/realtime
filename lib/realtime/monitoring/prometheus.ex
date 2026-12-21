# Based on https://github.com/rkallos/peep/blob/708546ed069aebdf78ac1f581130332bd2e8b5b1/lib/peep/prometheus.ex
defmodule Realtime.Monitoring.Prometheus do
  @moduledoc """
  Prometheus exporter module.

  The output has the same series as `Peep.Prometheus.export/1`. The order of the series
  inside one metric can differ.

  It is faster than Peep's exporter because:

    * `scrape/1` reads the storage directly and merges the Peep global tags into each
      distinct tag map once, not into every series as `Peep.get_all_metrics/1` does.
    * The labels of each distinct tag map are formatted once, as one binary, and reused
      by every metric that has the same tags. A temporary ETS table holds them.
    * The bucket bounds of a distribution are sorted and formatted once per metric.
  """

  require Peep.Persistent

  alias Telemetry.Metrics.{Counter, Distribution, LastValue, Sum}

  @doc """
  Reads every metric of the Peep instance `name` and returns the Prometheus text as one
  binary.
  """
  @spec scrape(atom()) :: iodata
  def scrape(name) do
    case Peep.Persistent.fetch(name) do
      Peep.Persistent.persistent(storage: {storage_mod, storage}, global_tags: global_tags) = persistent ->
        storage
        |> storage_mod.get_all_metrics(persistent)
        |> export(global_tags)

      _ ->
        export(%{})
    end
  end

  @doc """
  Formats metrics as returned by `c:Peep.Storage.get_all_metrics/2`.

  `global_tags` are merged into the tags of every series, and the tags of a series win.
  Give an empty map when the tags already hold them, as with `Peep.get_all_metrics/1`.
  """
  @spec export(map(), map()) :: iodata()
  def export(metrics, global_tags \\ %{}) do
    cache = :ets.new(:cache, [:set, :private, read_concurrency: false, write_concurrency: :auto])

    result = [Enum.map(metrics, &format(&1, cache, global_tags)), "# EOF\n"]
    :ets.delete(cache)
    result
  end

  defp format({%Counter{}, _series} = metric, cache, global_tags) do
    format_standard(metric, "counter", cache, global_tags)
  end

  defp format({%Sum{} = spec, _series} = metric, cache, global_tags) do
    format_standard(metric, spec.reporter_options[:prometheus_type] || "counter", cache, global_tags)
  end

  defp format({%LastValue{} = spec, _series} = metric, cache, global_tags) do
    format_standard(metric, spec.reporter_options[:prometheus_type] || "gauge", cache, global_tags)
  end

  defp format({%Distribution{} = metric, tagged_series}, cache, global_tags) do
    name = format_name(metric.name, cache)
    help = ["# HELP ", name, " ", escape_help(metric.description)]
    type = ["# TYPE ", name, " histogram"]
    factor = conversion_factor(metric)
    bounds = series_bounds(tagged_series, factor)

    distributions =
      Enum.map(tagged_series, fn {tags, buckets} ->
        format_distribution(name, labels(tags, cache, global_tags), buckets, bounds, factor)
      end)

    [help, ?\n, type, ?\n, distributions]
  end

  # Every series of one distribution comes from the same bucket calculator, so they share
  # the bounds of the first series. format_distribution/5 checks the size of each series.
  defp series_bounds(series, _factor) when series == %{}, do: {0, []}

  defp series_bounds(series, factor) do
    {_tags, buckets, _iter} = series |> :maps.iterator() |> :maps.next()
    bucket_bounds(buckets, factor)
  end

  # The bounds sorted by exported value, each with its formatted `le` label. The size
  # counts the :sum and :infinity keys too.
  defp bucket_bounds(buckets, factor) do
    bounds =
      buckets
      |> Map.drop([:sum, :infinity])
      |> Map.keys()
      |> Enum.map(&{convert(&1, factor), &1})
      |> Enum.sort()
      |> Enum.map(fn {converted, bound} -> {bound, [format_value(converted), "\"} "]} end)

    {length(bounds) + 2, bounds}
  end

  defp format_distribution(name, labels, buckets, {size, bounds}, factor) when map_size(buckets) == size do
    {bucket_partial, labels_done} =
      case labels do
        nil -> {[name, "_bucket{le=\""], ?\s}
        labels -> {[name, "_bucket{", labels, ",le=\""], [?{, labels, "} "]}
      end

    {samples, count} =
      Enum.map_reduce(bounds, 0, fn {bound, le}, acc ->
        acc = acc + Map.fetch!(buckets, bound)
        {[bucket_partial, le, Integer.to_string(acc), ?\n], acc}
      end)

    sum = buckets |> Map.get(:sum, 0) |> convert(factor)
    total = Integer.to_string(count + Map.get(buckets, :infinity, 0))

    [
      samples,
      [bucket_partial, "+Inf\"} ", total, ?\n],
      [name, "_sum", labels_done, format_value(sum), ?\n],
      [name, "_count", labels_done, total, ?\n]
    ]
  end

  # A series with other bucket keys than the first one gets its own bounds.
  defp format_distribution(name, labels, buckets, _bounds, factor) do
    format_distribution(name, labels, buckets, bucket_bounds(buckets, factor), factor)
  end

  defp format_standard({metric, series}, type, cache, global_tags) do
    name = format_name(metric.name, cache)
    help = ["# HELP ", name, " ", escape_help(metric.description)]
    type = ["# TYPE ", name, " ", to_string(type)]
    factor = conversion_factor(metric)

    samples =
      Enum.map(series, fn {tags, value} ->
        value = convert(value, factor)

        case labels(tags, cache, global_tags) do
          nil -> [name, " ", format_value(value), ?\n]
          labels -> [name, ?{, labels, "} ", format_value(value), ?\n]
        end
      end)

    [help, ?\n, type, ?\n, samples]
  end

  defp conversion_factor(%Counter{}), do: 1
  defp conversion_factor(%{reporter_options: opts}), do: Keyword.get(opts, :peep_export_conversion_factor, 1)

  defp convert(value, 1), do: value
  defp convert(value, factor) when is_number(value), do: value * factor
  defp convert(value, _factor), do: value

  # The labels of one tag map as one binary, or nil when the series has no labels.
  defp labels(tags, _cache, global_tags) when tags == %{} and global_tags == %{}, do: nil

  defp labels(tags, cache, global_tags) do
    key = {:labels, tags}

    case :ets.lookup_element(cache, key, 2, nil) do
      nil ->
        result =
          global_tags
          |> Map.merge(tags)
          |> Enum.sort()
          |> Enum.map_intersperse(?,, fn {k, v} -> [to_string(k), "=\"", escape(v), ?"] end)
          |> IO.iodata_to_binary()

        :ets.insert(cache, {key, result})
        result

      result ->
        result
    end
  end

  defp format_name(name, cache) do
    case :ets.lookup_element(cache, name, 2, nil) do
      nil ->
        result =
          name
          |> Enum.join("_")
          |> format_name_start()
          |> IO.iodata_to_binary()

        :ets.insert(cache, {name, result})
        result

      result ->
        result
    end
  end

  # Name must start with an ascii letter
  defp format_name_start(<<h, rest::binary>>) when h not in ?A..?Z and h not in ?a..?z,
    do: format_name_start(rest)

  defp format_name_start(<<rest::binary>>),
    do: format_name_rest(rest, <<>>)

  # Otherwise only letters, numbers, or _
  defp format_name_rest(<<h, rest::binary>>, acc)
       when h in ?A..?Z or h in ?a..?z or h in ?0..?9 or h == ?_,
       do: format_name_rest(rest, [acc, h])

  defp format_name_rest(<<_, rest::binary>>, acc), do: format_name_rest(rest, acc)
  defp format_name_rest(<<>>, acc), do: acc

  defp format_value(true), do: "1"
  defp format_value(false), do: "0"
  defp format_value(nil), do: "0"
  defp format_value(n) when is_integer(n), do: Integer.to_string(n)
  defp format_value(f) when is_float(f), do: Float.to_string(f)

  defp escape(nil), do: "nil"

  defp escape(value) do
    value
    |> safe_to_string()
    |> do_escape(<<>>)
  end

  defp safe_to_string(value) do
    case String.Chars.impl_for(value) do
      nil -> inspect(value)
      _ -> to_string(value)
    end
  end

  defp do_escape(<<?\", rest::binary>>, acc), do: do_escape(rest, [acc, ?\\, ?\"])
  defp do_escape(<<?\\, rest::binary>>, acc), do: do_escape(rest, [acc, ?\\, ?\\])
  defp do_escape(<<?\n, rest::binary>>, acc), do: do_escape(rest, [acc, ?\\, ?n])
  defp do_escape(<<h, rest::binary>>, acc), do: do_escape(rest, [acc, h])
  defp do_escape(<<>>, acc), do: acc

  defp escape_help(value) do
    value
    |> to_string()
    |> escape_help(<<>>)
  end

  defp escape_help(<<?\\, rest::binary>>, acc), do: escape_help(rest, <<acc::binary, ?\\, ?\\>>)
  defp escape_help(<<?\n, rest::binary>>, acc), do: escape_help(rest, <<acc::binary, ?\\, ?n>>)
  defp escape_help(<<h, rest::binary>>, acc), do: escape_help(rest, <<acc::binary, h>>)
  defp escape_help(<<>>, acc), do: acc
end
