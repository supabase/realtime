# The workload of the presence scale test: which channels exist, and on which node, tenant and topic
# each one is. The coordinator in dev/bench/presence_scale.exs builds a plan for each shape that it
# tests. The module has no side effect and needs no cluster.
#
# A channel is one subscriber and one entry. The plan has `entries` channels in `tenants` tenants.
#
# Tenant sizes follow a power law over the rank of the tenant. The tenant of rank `r` gets a share
# of the entries in proportion to `r` to the power of minus `tenant_exponent`. Each tenant has at
# least one entry. An exponent of 0 gives equal tenants. A higher exponent gives the first tenants
# a larger share.
#
# Topic sizes follow a power law too. The plan splits the entries of a tenant into topics. It draws
# the size of each topic at random: the chance of a size `k` is in proportion to `k` to the power of
# minus `topic_exponent`, and `k` is at most the entries of the tenant that have no topic yet. A
# high exponent gives one entry for each topic. An exponent of 0 gives every size the same chance.
# A negative exponent prefers the largest size, and the tenant gets few topics.
#
# Each channel goes to a node at random. A small tenant is then on few nodes and a large tenant is
# on all of them.
#
# The same settings and the same seed give the same plan.

defmodule PresenceScale.Plan do
  @moduledoc false

  @doc """
  Builds the plan for `settings`: a map with the keys `nodes`, `tenants`, `entries`,
  `tenant_exponent`, `topic_exponent` and `seed`, and the optional key `copies`. With `copies`, the
  plan makes the tenant sizes of `tenants / copies` tenants and `entries / copies` entries, and
  repeats them `copies` times. The default is 1.

  Returns a map with these keys:

    * `channels` - a list of `{node, tenant, topic, key}`. The four values are integers from 1.
      `topic` counts the topics of its tenant. `key` is unique in the plan.
    * `facts` - the numbers that describe the plan, for the report.
  """
  def build(%{nodes: nodes, tenants: tenants, entries: entries} = settings) do
    if entries < tenants do
      raise "the plan has #{entries} entries for #{tenants} tenants. Each tenant needs at least one entry"
    end

    sizes = tenant_sizes(tenants, entries, settings.tenant_exponent, Map.get(settings, :copies, 1))
    weights = cumulative_weights(hd(sizes), settings.topic_exponent)
    rng = :rand.seed_s(:exsss, {settings.seed, 7919, 104_729})

    {channels, topic_sizes, _rng, _key} =
      sizes
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], rng, 0}, fn {size, tenant}, {channels, topic_sizes, rng, key} ->
        {topics, rng} = split(size, weights, rng, [])
        {channels, rng, key} = place(topics, tenant, nodes, channels, rng, key)
        {channels, topics ++ topic_sizes, rng, key}
      end)

    %{channels: channels, facts: facts(channels, sizes, topic_sizes, nodes)}
  end

  # The entries of each tenant. The plan has `copies` copies of the same tenant sizes, one after the
  # other, so the first tenant is a largest tenant.
  defp tenant_sizes(tenants, entries, exponent, copies) do
    if rem(tenants, copies) != 0 or rem(entries, copies) != 0 do
      raise "#{copies} copies do not divide #{tenants} tenants and #{entries} entries"
    end

    div(tenants, copies)
    |> tenant_sizes(div(entries, copies), exponent)
    |> List.duplicate(copies)
    |> Enum.concat()
  end

  # The entries of each tenant, largest first. Every tenant gets one entry. The rest go by weight,
  # and the fractions that remain go to the tenants with the largest fraction.
  defp tenant_sizes(tenants, entries, exponent) do
    weights = for rank <- 1..tenants, do: :math.pow(rank, -exponent)
    sum = Enum.sum(weights)
    spare = entries - tenants
    raw = Enum.map(weights, &(spare * &1 / sum))
    floors = Enum.map(raw, &trunc/1)

    extra =
      raw
      |> Enum.with_index()
      |> Enum.sort_by(fn {value, index} -> {-(value - trunc(value)), index} end)
      |> Enum.take(spare - Enum.sum(floors))
      |> MapSet.new(&elem(&1, 1))

    floors
    |> Enum.with_index()
    |> Enum.map(fn {part, index} -> 1 + part + if(index in extra, do: 1, else: 0) end)
    |> Enum.sort(:desc)
  end

  # Element `k - 1` is the sum of the weights of the topic sizes 1 to `k`.
  defp cumulative_weights(largest, exponent) do
    1..largest
    |> Enum.map(&:math.pow(&1, -exponent))
    |> Enum.scan(&+/2)
    |> List.to_tuple()
  end

  # Splits `remaining` entries into topics. Returns the sizes of the topics.
  defp split(0, _weights, rng, sizes), do: {sizes, rng}

  defp split(remaining, weights, rng, sizes) do
    {uniform, rng} = :rand.uniform_s(rng)
    size = search(weights, uniform * elem(weights, remaining - 1), 1, remaining)
    split(remaining - size, weights, rng, [size | sizes])
  end

  # The smallest size whose cumulative weight reaches `target`.
  defp search(_weights, _target, size, size), do: size

  defp search(weights, target, low, high) do
    middle = div(low + high, 2)

    if elem(weights, middle - 1) >= target,
      do: search(weights, target, low, middle),
      else: search(weights, target, middle + 1, high)
  end

  # Gives each entry of each topic a node and a key.
  defp place(topics, tenant, nodes, channels, rng, key) do
    topics
    |> Enum.with_index(1)
    |> Enum.reduce({channels, rng, key}, fn {size, topic}, acc ->
      Enum.reduce(1..size, acc, fn _, {channels, rng, key} ->
        {node, rng} = :rand.uniform_s(nodes, rng)
        {[{node, tenant, topic, key + 1} | channels], rng, key + 1}
      end)
    end)
  end

  defp facts(channels, tenant_sizes, topic_sizes, nodes) do
    by_topic = Enum.group_by(channels, fn {_node, tenant, topic, _key} -> {tenant, topic} end, &elem(&1, 0))
    shared = for {_topic, on} <- by_topic, on |> Enum.uniq() |> length() > 1, do: length(on)
    trackers = channels |> Enum.map(fn {node, tenant, _topic, _key} -> {node, tenant} end) |> Enum.uniq()
    by_node = Enum.frequencies_by(channels, &elem(&1, 0))

    # For each entry, the entries of its topic that are on another node. A change of the entry goes
    # to that many subscribers on other nodes.
    remote =
      for {_topic, on} <- by_topic, {_node, here} <- Enum.frequencies(on), reduce: 0 do
        sum -> sum + here * (length(on) - here)
      end

    %{
      nodes: nodes,
      tenants: length(tenant_sizes),
      entries: length(channels),
      largest_tenant: hd(tenant_sizes),
      topics: length(topic_sizes),
      largest_topic: Enum.max(topic_sizes),
      # A tracker is one tenant on one node.
      trackers: length(trackers),
      # The topics that have entries on more than one node, and the entries in them. Only these
      # topics give a notify latency between nodes.
      topics_on_many_nodes: length(shared),
      entries_in_topics_on_many_nodes: Enum.sum(shared),
      # The mean, over the entries, of the subscribers on other nodes that a change goes to.
      subscribers_on_other_nodes: remote / length(channels),
      # The mean, over the entries, of the subscribers that a change goes to: the entries of its
      # topic, on all nodes. This is the size of the topic that an average entry is in.
      subscribers_for_each_change: Enum.sum(for size <- topic_sizes, do: size * size) / length(channels),
      entries_on_smallest_node: by_node |> Map.values() |> Enum.min(fn -> 0 end),
      entries_on_largest_node: by_node |> Map.values() |> Enum.max(fn -> 0 end)
    }
  end
end
