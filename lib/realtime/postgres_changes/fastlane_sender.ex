defmodule Realtime.PostgresChanges.FastlaneSender do
  @moduledoc """
  Delivers Postgres Changes v2 through `Realtime.PubSub`. A channel subscribes to one topic per
  subscription id with this module as its `Phoenix.PubSub.Sender`, so a change costs only the
  subscribers it reaches. A channel whose bindings match the same change gets one frame naming
  every matched id.

  Another node gets each change once, published by the tenant's remote sender to that node's
  `#{inspect(__MODULE__)}` subscriber, which fans it out there. All of a tenant's changes leave from
  that one process, so they reach each node in order.
  """

  @behaviour Phoenix.PubSub.Sender

  alias Phoenix.Socket.Broadcast
  alias Realtime.PostgresChanges
  alias RealtimeWeb.TenantBroadcaster

  @pubsub Realtime.PubSub
  @node_topic "postgres_changes_v2"
  @templates {__MODULE__, :templates}
  @parallel_from 1_000
  @per_task 250
  @parallel_timeout 15_000

  @json_serializers [
    Phoenix.Socket.V1.JSONSerializer,
    Phoenix.Socket.V2.JSONSerializer,
    RealtimeWeb.Socket.V2Serializer
  ]

  @doc false
  def child_spec(_opts) do
    subscribe = fn -> Phoenix.PubSub.subscribe(@pubsub, @node_topic, sender: {__MODULE__, :node}) end
    %{id: __MODULE__, start: {Agent, :start_link, [subscribe, [name: __MODULE__]]}}
  end

  @doc "Subscribes the calling channel process to its subscription ids, replacing earlier subscriptions to them."
  @spec subscribe(String.t(), tuple()) :: :ok
  def subscribe(tenant_id, {:subscriber_fastlane, fastlane_pid, serializer, ids, topic, is_new_api}) do
    topic_json = json(topic)

    for {bin_id, id} <- ids do
      metadata = {:channel, fastlane_pid, serializer, topic, is_new_api, topic_json, {bin_id, id, json([id])}, ids}
      :ok = Phoenix.PubSub.unsubscribe(@pubsub, topic(tenant_id, bin_id))
      :ok = Phoenix.PubSub.subscribe(@pubsub, topic(tenant_id, bin_id), sender: {__MODULE__, metadata})
    end

    :ok
  end

  @doc """
  Sends a change to the channels of `sub_ids` on this node and returns once every send is done, so
  the next change can't overtake it. Fan-outs of #{@parallel_from} ids or more run in parallel.
  """
  @spec deliver(String.t(), String.t(), binary(), [binary()]) :: :ok
  def deliver(tenant_id, type, payload, sub_ids) do
    message = {__MODULE__, tenant_id, type, payload, MapSet.new(sub_ids)}
    count = length(sub_ids)

    if count < @parallel_from,
      do: broadcast(sub_ids, message),
      else: broadcast_parallel(sub_ids, count, message)
  end

  defp broadcast_parallel(sub_ids, count, {_, tenant_id, _, _, _} = message) do
    schedulers = System.schedulers_online()
    chunks = Enum.chunk_every(sub_ids, max(@per_task, div(count + schedulers - 1, schedulers)))

    {:via, PartitionSupervisor, {PostgresChanges.TaskSupervisors, tenant_id}}
    |> Task.Supervisor.async_stream_nolink(chunks, &broadcast(&1, message),
      ordered: false,
      timeout: @parallel_timeout,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.each(fn
      {:ok, :ok} -> :ok
      {:exit, {chunk, :timeout}} -> PostgresChanges.undelivered(tenant_id, :fanout_timeout, length(chunk))
      {:exit, {chunk, _reason}} -> PostgresChanges.undelivered(tenant_id, :send_failed, length(chunk))
    end)
  end

  # Each id is its own topic, so templates live in the process dictionary for the change's broadcasts.
  defp broadcast(sub_ids, {_, tenant_id, _, _, _} = message) do
    Process.put(@templates, %{})
    Enum.each(sub_ids, &Phoenix.PubSub.local_broadcast(@pubsub, topic(tenant_id, &1), message))
  after
    Process.delete(@templates)
  end

  @doc "Starts the tenant's remote sender, linked to the caller: the one process its changes leave for other nodes from."
  @spec start_remote(map()) :: pid()
  def start_remote(tenant_metadata) do
    :erlang.spawn_opt(fn -> remote_loop(tenant_metadata) end, [:link, message_queue_data: :off_heap])
  end

  @spec deliver_remote(pid(), node(), String.t(), binary(), [binary()]) :: :ok
  def deliver_remote(remote, node, type, payload, sub_ids) do
    Kernel.send(remote, {:deliver, node, type, payload, sub_ids})
    :ok
  end

  defp remote_loop(%{tenant: tenant_id} = tenant_metadata) do
    receive do
      {:deliver, node, type, payload, sub_ids} ->
        message = {__MODULE__, :node, tenant_id, type, payload, sub_ids}
        TenantBroadcaster.pubsub_direct_broadcast(node, tenant_metadata, @node_topic, message, :postgres_changes)
        remote_loop(tenant_metadata)
    end
  end

  @impl Phoenix.PubSub.Sender
  def send(_pid, :node, {__MODULE__, :node, tenant_id, type, payload, sub_ids}, state) do
    deliver(tenant_id, type, payload, sub_ids)
    state
  end

  def send(_pid, {:channel, _, _, _, _, _, own, ids} = metadata, {__MODULE__, tenant_id, type, payload, matched}, state) do
    state = state || %{tenant_id: tenant_id, failed: 0}

    case reported(own, ids, matched) do
      nil -> state
      reported -> send_frame(metadata, reported, type, payload, state)
    end
  end

  @impl Phoenix.PubSub.Sender
  def finalize(%{failed: failed, tenant_id: tenant_id}) when failed > 0,
    do: PostgresChanges.undelivered(tenant_id, :send_failed, failed)

  def finalize(_state), do: :ok

  @doc false
  def topic(tenant_id, bin_id), do: "postgres_changes_v2:" <> tenant_id <> ":" <> bin_id

  # The channel's first matched id sends one frame for all of them; the others skip.
  defp reported({_bin_id, id, ids_json}, [_], _matched), do: {[id], ids_json}

  defp reported({own, _id, _ids_json}, ids, matched) do
    case for({bin_id, id} <- ids, MapSet.member?(matched, bin_id), do: {bin_id, id}) do
      [{^own, _} | _] = reported -> reported |> Enum.map(&elem(&1, 1)) |> then(&{&1, json(&1)})
      _ -> nil
    end
  end

  defp send_frame(metadata, {ids, ids_json}, type, payload, state) do
    {:channel, fastlane_pid, serializer, topic, is_new_api, topic_json, _own, _ids} = metadata
    template = template(serializer, is_new_api, type, payload)

    Kernel.send(
      fastlane_pid,
      frame(template, {serializer, topic, is_new_api, topic_json}, {ids, ids_json}, type, payload)
    )

    state
  rescue
    _ -> %{state | failed: state.failed + 1}
  end

  defp template(serializer, is_new_api, type, payload) do
    key = {serializer, is_new_api}

    case Process.get(@templates) do
      %{^key => template} ->
        template

      %{} = templates ->
        template = build_template(serializer, is_new_api, type, payload)
        Process.put(@templates, Map.put(templates, key, template))
        template

      nil ->
        build_template(serializer, is_new_api, type, payload)
    end
  end

  defp json(term) do
    term |> Jason.encode_to_iodata!() |> IO.iodata_to_binary()
  rescue
    _ -> nil
  end

  @topic_hole "realtime-fastlane-topic"
  @ids_hole "realtime-fastlane-ids"
  @data_hole "realtime-fastlane-data"

  # The holes are found in the encoded bytes rather than written out here: the order of a
  # broadcast's keys follows the atom table, which differs between nodes.
  defp build_template(serializer, is_new_api, type, payload) when serializer in @json_serializers do
    broadcast = broadcast(@topic_hole, is_new_api, Jason.Fragment.new(@ids_hole), type, Jason.Fragment.new(@data_hole))
    holes = %{~s("#{@topic_hole}") => :topic, @data_hole => payload}
    holes = if is_new_api, do: Map.put(holes, @ids_hole, :ids), else: holes

    with {:socket_push, opcode, iodata} <- serializer.fastlane!(broadcast),
         {:ok, parts} <- split(IO.iodata_to_binary(iodata), holes) do
      {:template, opcode, parts}
    else
      _ -> fallback(serializer)
    end
  rescue
    _ -> fallback(serializer)
  end

  defp build_template(_serializer, _is_new_api, _type, _payload), do: :encode

  defp fallback(serializer) do
    :telemetry.execute([:realtime, :postgres_changes, :fastlane, :fallback], %{count: 1}, %{serializer: serializer})
    :encode
  end

  defp split(binary, holes) do
    matches = :binary.matches(binary, Map.keys(holes))
    found = Enum.map(matches, fn {at, len} -> binary_part(binary, at, len) end)

    if Enum.sort(found) == Enum.sort(Map.keys(holes)) do
      {parts, from} =
        Enum.flat_map_reduce(matches, 0, fn {at, len}, from ->
          {[binary_part(binary, from, at - from), Map.fetch!(holes, binary_part(binary, at, len))], at + len}
        end)

      {:ok, parts ++ [binary_part(binary, from, byte_size(binary) - from)]}
    else
      :error
    end
  end

  defp frame({:template, opcode, parts}, {_, _, _, topic_json}, {_ids, ids_json}, _type, _payload)
       when is_binary(topic_json) and is_binary(ids_json),
       do: {:socket_push, opcode, fill(parts, topic_json, ids_json)}

  defp frame(_template, {serializer, topic, is_new_api, _topic_json}, {ids, _ids_json}, type, payload),
    do: serializer.fastlane!(broadcast(topic, is_new_api, ids, type, Jason.Fragment.new(payload)))

  defp broadcast(topic, true = _is_new_api, ids, _type, data),
    do: %Broadcast{topic: topic, event: "postgres_changes", payload: %{ids: ids, data: data}}

  defp broadcast(topic, false = _is_new_api, _ids, type, data), do: %Broadcast{topic: topic, event: type, payload: data}

  defp fill([], _topic_json, _ids_json), do: []
  defp fill([:topic | parts], topic_json, ids_json), do: [topic_json | fill(parts, topic_json, ids_json)]
  defp fill([:ids | parts], topic_json, ids_json), do: [ids_json | fill(parts, topic_json, ids_json)]
  defp fill([part | parts], topic_json, ids_json), do: [part | fill(parts, topic_json, ids_json)]
end
