# The code that runs on each node of the presence scale test. The coordinator in
# dev/bench/presence_scale.exs loads this file on every node and calls it with RPC.
#
# The node measures with the telemetry events of the server:
#
#   [:realtime, :presence, :track, :duration]   the time of each track, update and untrack call
#   [:realtime, :presence, :notify, :latency]   the time from a track call to the dispatch of its
#                                               diff to a subscriber
#   [:realtime, :presence, :notify, :discarded] a diff that the server does not time, because it
#                                               took more than 30 s
#   [:rollcall, :tracker, :publish]             the time of each call to the publish function of the
#                                               Rollcall transport
#
# These are the events behind the two presence SLOs. The node uses the presence API of the server,
# `Realtime.Presence`, so the same code measures both backends.
#
# The node also samples the mailboxes of the Rollcall trackers and of their publishers once a second,
# and keeps the longest of each stage. A Rollcall version with no publisher has no publisher figure.
# It samples the memory of the node, `:erlang.memory(:total)`, at the same time, and keeps the
# largest of each stage.

defmodule PresenceScale.Node do
  @moduledoc false

  alias Realtime.Presence

  @owner PresenceScale.Node.Owner

  # Stage 0 collects everything outside a measured stage. A measured stage has a number from 1.
  @max_stages 32

  # A latency histogram has one bucket for each millisecond. The last bucket of the track histogram
  # also takes each call that failed, so a failed call counts as the slowest call. The last bucket
  # of the notify histogram also takes each diff that the server discarded as too late.
  @track_buckets 10_001
  @notify_buckets 30_001

  # The key of a mark in the process dictionary of a channel. The track handler sets the mark when
  # it records a call that failed.
  @failed_call {__MODULE__, :failed_call}

  # The slots of the counter array of each stage. A slot number is its offset from 1.
  @slot_count 3
  @issued 1
  @completed 2
  @failed 3

  # The slots of the Rollcall array of each stage. A slot number is its offset from 1. The queue
  # slots hold the longest mailbox, plus 1, so 0 means that no process was seen.
  @rollcall_slots 5
  @publish_count 1
  @publish_total_us 2
  @publish_max_us 3
  @tracker_queue 4
  @publisher_queue 5

  @sample_ms 1_000
  @rollcall Realtime.Presence.Rollcall

  ## Setup

  # Creates the counters, the sinks and the telemetry handlers of this node. They belong
  # to the owner process, which lives until the node stops. An RPC process exits at the end of the
  # call and would take them with it.
  def init(sink_count) do
    stop_reconnector()

    case Agent.start(fn -> boot(sink_count) end, name: @owner) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> raise "the scale node is already initialised"
    end
  end

  # Every 5 minutes the reconnector starts a database connection for each tenant with local users.
  # The test gives every tenant a local user, and its tenants have no database. A step that runs
  # longer than 5 minutes would then start thousands of connections that fail, in the middle of
  # the measurement.
  defp stop_reconnector do
    case Supervisor.terminate_child(Realtime.Supervisor, Realtime.Tenants.Reconnector) do
      :ok -> :ok
      {:error, :not_found} -> raise "the scale node has no Realtime.Tenants.Reconnector to stop"
    end
  end

  defp boot(sink_count) do
    state = %{
      ops: :counters.new(@max_stages * @slot_count, [:write_concurrency]),
      track: :counters.new(@max_stages * @track_buckets, [:atomics]),
      notify: :counters.new(@max_stages * @notify_buckets, [:atomics]),
      rollcall: :atomics.new(@max_stages * @rollcall_slots, signed: false),
      memory: :atomics.new(@max_stages, signed: false),
      sink_queue: :atomics.new(@max_stages, signed: false),
      stage: :atomics.new(1, []),
      sinks: for(_ <- 1..sink_count, do: spawn(&sink/0))
    }

    :persistent_term.put(__MODULE__, state)
    spawn(fn -> sample_loop(state) end)

    :telemetry.attach(
      {__MODULE__, :publish},
      [:rollcall, :tracker, :publish],
      &__MODULE__.handle_publish/4,
      state
    )

    :telemetry.attach(
      {__MODULE__, :track},
      [:realtime, :presence, :track, :duration],
      &__MODULE__.handle_track/4,
      state
    )

    :telemetry.attach(
      {__MODULE__, :notify},
      [:realtime, :presence, :notify, :latency],
      &__MODULE__.handle_notify/4,
      state
    )

    :telemetry.attach(
      {__MODULE__, :discarded},
      [:realtime, :presence, :notify, :discarded],
      &__MODULE__.handle_discarded/4,
      state
    )

    # `clients` has one list of channels for each join call.
    %{generator: nil, clients: []}
  end

  # Registers a listener for each tenant, as a connected client does, then makes sure the Rollcall
  # tracker runs. Rollcall sends its heartbeats only to the nodes that joined the Muster group of the
  # tenant. The channel makes the same calls when a client joins.
  def watch(tenants) do
    listener = spawn(fn -> Process.sleep(:infinity) end)
    scope = Application.get_env(:realtime, :muster_scope)

    for tenant <- tenants do
      :ok = Realtime.UsersCounter.add(listener, tenant)
      :ok = Forum.Muster.join(scope, tenant, listener)
      :ok = Presence.watch(tenant)
    end

    :ok
  end

  # Starts one process for each channel and waits until every channel has joined. `specs` is a list
  # of `{tenant, sub_topic, key}`. A channel joins as the real channel does: it subscribes to its
  # topic, reads the state of the topic, and tracks its own entry. The fan-out of the backend sends
  # each diff to the sink of each subscribed channel through the dispatcher of the server, so the
  # backend pays the cost of every channel on the topic. The sinks drop what they get. After the
  # join, the channel makes the changes that the load generator sends it, one call at a time.
  def join(specs, meta_bytes) do
    parent = self()
    ref = make_ref()
    pad = :binary.copy("x", meta_bytes)
    sinks = List.to_tuple(state().sinks)

    pids =
      for {{tenant, sub_topic, key}, index} <- Enum.with_index(specs) do
        client = %{
          tenant: tenant,
          topic: Realtime.Tenants.tenant_topic(tenant, sub_topic),
          key: key,
          meta: %{"pad" => pad},
          updates: 0,
          # True after a change that removed the entry and did not add it back. The next change
          # tracks the entry first.
          needs_track: false,
          sink: elem(sinks, rem(index, tuple_size(sinks)))
        }

        spawn(fn -> start_client(parent, ref, client) end)
      end

    for _ <- pids do
      receive do
        {^ref, {:ok, _, _}} -> :ok
        {^ref, error} -> raise "a channel did not join: #{inspect(error, limit: 20, printable_limit: 300)}"
      after
        120_000 -> raise "a channel did not join within 120 s"
      end
    end

    Agent.update(@owner, fn st -> %{st | clients: [pids | st.clients]} end)
    length(pids)
  end

  # A digest of the entries that this node holds for each tenant. `tenant_topics` is a list of
  # `{tenant, sub_topics}`. Returns a list of `{tenant, hash, count}`. Two nodes that hold the same
  # entries of a tenant return the same hash. The hash covers the topic, the key and the ref of each
  # entry. A change gives an entry a new ref, so the hash also shows a change that a node missed.
  def digest(tenant_topics) do
    for {tenant, sub_topics} <- tenant_topics do
      entries =
        for sub_topic <- sub_topics,
            {key, %{metas: metas}} <- Presence.list(tenant, Realtime.Tenants.tenant_topic(tenant, sub_topic)),
            meta <- metas,
            do: {sub_topic, key, meta[:phx_ref] || meta["phx_ref"]}

      {tenant, :erlang.phash2(Enum.sort(entries)), length(entries)}
    end
  end

  ## Load

  # Starts the load generator. It makes `rate` changes each second. A change picks a channel of this
  # node at random and sends it a message. The channel makes the change when it gets the message.
  # The count of changes that are due follows the rate from the start and does not wait for the
  # channels, so a slow backend shows as latency and does not slow the load down. The generator wakes
  # every 5 ms or later and sends the changes that are due. A share of `rejoin_share` of the changes
  # untrack and track an entry. The rest update an entry.
  def start_load(rate, rejoin_share) do
    Agent.update(@owner, fn
      %{generator: nil, clients: batches} = st ->
        case batches |> List.flatten() |> List.to_tuple() do
          {} -> st
          clients -> %{st | generator: spawn(fn -> generate(clients, rate, rejoin_share, state()) end)}
        end

      _ ->
        raise "the load is already running"
    end)
  end

  def stop_load do
    pid = Agent.get_and_update(@owner, fn st -> {st.generator, %{st | generator: nil}} end)

    if pid do
      ref = Process.monitor(pid)
      send(pid, :stop)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    :ok
  end

  defp generate(clients, rate, rejoin_share, state) do
    loop(clients, tuple_size(clients), rate, rejoin_share, state, now_us(), 0)
  end

  defp loop(clients, n, rate, rejoin_share, state, start, issued) do
    receive do
      :stop -> :ok
    after
      0 ->
        due = trunc((now_us() - start) * rate / 1_000_000)
        stage = :atomics.get(state.stage, 1)

        for _ <- issued..(due - 1)//1 do
          kind = if :rand.uniform() < rejoin_share, do: :rejoin, else: :update
          send(elem(clients, :rand.uniform(n) - 1), {:op, stage, kind})
        end

        if due > issued, do: :counters.add(state.ops, stage * @slot_count + @issued, due - issued)

        Process.sleep(5)
        loop(clients, n, rate, rejoin_share, state, start, max(due, issued))
    end
  end

  # A join that raises or exits goes to the caller as an error, so the caller does not wait for a
  # channel that is gone. A channel that did not join has no entry and makes no change.
  defp start_client(parent, ref, client) do
    result =
      try do
        join_client(client)
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    send(parent, {ref, result})

    # The state from the join stays on the heap until the next garbage collection. A client makes few
    # calls, so that can be never. A copy of the topic state in each client gives the test a memory of
    # entries times topic size.
    :erlang.garbage_collect()
    if match?({:ok, _, _}, result), do: client_loop(client)
  end

  # What a channel does when it joins. The real channel pushes the state to the client after the
  # read. The push is not part of the presence backend, so it is left out.
  defp join_client(client) do
    metadata =
      RealtimeWeb.RealtimeChannel.MessageDispatcher.fastlane_metadata(
        client.sink,
        RealtimeWeb.Socket.V2Serializer,
        client.topic,
        :error,
        client.tenant
      )

    :ok = Phoenix.PubSub.subscribe(Realtime.PubSub, client.topic, metadata: metadata)
    :ok = Presence.watch(client.tenant)
    _state = Presence.list(client.tenant, client.topic)
    track(client)
  end

  defp client_loop(client) do
    receive do
      {:op, stage, kind} -> client |> run_op(stage, kind) |> client_loop()
    end
  end

  defp run_op(client, stage, kind) do
    # A call that times out exits. A call can also raise, for example when the server cannot read
    # the feature flags of the tenant. Both are a failed change, and the channel lives on.
    Process.delete(@failed_call)

    result =
      try do
        apply_op(client, kind)
      catch
        _kind, _reason -> :error
      end

    case result do
      {:ok, client} ->
        count(stage, @completed)
        client

      :error ->
        count(stage, @failed)
        # The server times a call after it has read the mode of the tenant. A change that fails
        # before that has no track event, so the channel records the failed call itself.
        unless Process.delete(@failed_call), do: record_failed_call()
        # A change that removes the entry and then fails leaves the channel without its entry. A
        # real channel would track again. This channel tracks first in its next change.
        if kind == :rejoin, do: %{client | needs_track: true}, else: client
    end
  end

  defp apply_op(c, :update) do
    c = ensure_tracked(c)
    c = %{c | updates: c.updates + 1, meta: Map.put(c.meta, "updates", c.updates + 1)}

    case track(c) do
      {:ok, _, _} -> {:ok, c}
      _ -> :error
    end
  end

  defp apply_op(c, :rejoin) do
    c = ensure_tracked(c)
    :ok = Presence.untrack(self(), c.tenant, c.topic, c.key)

    case track(c) do
      {:ok, _, _} -> {:ok, c}
      _ -> :error
    end
  end

  defp ensure_tracked(%{needs_track: true} = c) do
    {:ok, _, _} = track(c)
    %{c | needs_track: false}
  end

  defp ensure_tracked(c), do: c

  defp track(c), do: Presence.track(self(), c.tenant, c.topic, c.key, c.meta)

  ## Stages

  # Makes `stage` the stage that the counters and the histograms record.
  def begin_stage(stage) when is_integer(stage) and stage >= 1 and stage < @max_stages do
    :atomics.put(state().stage, 1, stage)
    :ok
  end

  # Sends what follows to stage 0 again.
  def end_stage do
    :atomics.put(state().stage, 1, 0)
    :ok
  end

  # The changes of `stage` that the channels have not made yet.
  def pending(stage) do
    ops = ops(stage)
    ops.issued - ops.completed - ops.failed
  end

  # Everything that this node recorded for `stage`. A histogram is a list of `[milliseconds, count]`.
  # `memory_bytes` is the largest memory of the node in its samples, once a second. `sink_messages`
  # is the largest count of messages in the mailboxes of the sinks, added up over the sinks.
  def collect(stage) do
    state = state()

    %{
      ops: ops(stage),
      track: histogram(state.track, stage, @track_buckets),
      notify: histogram(state.notify, stage, @notify_buckets),
      rollcall: rollcall(stage),
      memory_bytes: :atomics.get(state.memory, stage),
      sink_messages: :atomics.get(state.sink_queue, stage)
    }
  end

  # The publish figures and the longest mailboxes of `stage`. A queue is `nil` when no process of
  # that kind was seen.
  defp rollcall(stage) do
    get = fn slot -> :atomics.get(state().rollcall, stage * @rollcall_slots + slot) end
    queue = fn slot -> if get.(slot) == 0, do: nil, else: get.(slot) - 1 end

    %{
      publish_count: get.(@publish_count),
      publish_total_us: get.(@publish_total_us),
      publish_max_us: get.(@publish_max_us),
      tracker_queue: queue.(@tracker_queue),
      publisher_queue: queue.(@publisher_queue)
    }
  end

  ## Mailboxes and memory

  defp sample_loop(state) do
    Process.sleep(@sample_ms)
    stage = :atomics.get(state.stage, 1)

    if stage > 0 do
      sample(state, stage)
      put_max(state.memory, stage, :erlang.memory(:total))
      put_max(state.sink_queue, stage, sink_messages(state.sinks))
    end

    sample_loop(state)
  end

  # The publisher of a tracker is linked to it and has the label `{:rollcall_publisher, scope}`.
  defp sample(state, stage) do
    for tracker <- trackers(), {:links, links} <- [Process.info(tracker, :links)] do
      put_queue(state, stage, @tracker_queue, tracker)

      for pid <- links, is_pid(pid), match?({:rollcall_publisher, _}, :proc_lib.get_label(pid)) do
        put_queue(state, stage, @publisher_queue, pid)
      end
    end
  end

  # The longest mailbox of a Rollcall tracker or publisher on this node now. 0 in the Phoenix mode.
  def queues do
    pids =
      for tracker <- trackers(),
          {:links, links} <- [Process.info(tracker, :links)],
          pid <- [tracker | links],
          is_pid(pid),
          pid == tracker or match?({:rollcall_publisher, _}, :proc_lib.get_label(pid)),
          do: pid

    Enum.reduce(pids, 0, fn pid, longest ->
      case Process.info(pid, :message_queue_len) do
        {:message_queue_len, length} -> max(length, longest)
        nil -> longest
      end
    end)
  end

  defp trackers do
    Registry.select(@rollcall, [{{:_, :"$1", :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  defp put_queue(state, stage, slot, pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> put_max(state.rollcall, stage * @rollcall_slots + slot, length + 1)
      nil -> :ok
    end
  end

  defp put_max(atomics, index, value) do
    current = :atomics.get(atomics, index)

    if value > current and :atomics.compare_exchange(atomics, index, current, value) != :ok,
      do: put_max(atomics, index, value),
      else: :ok
  end

  defp ops(stage) do
    state = state()
    get = fn slot -> :counters.get(state.ops, stage * @slot_count + slot) end

    %{issued: get.(@issued), completed: get.(@completed), failed: get.(@failed)}
  end

  defp histogram(counters, stage, buckets) do
    for bucket <- 0..(buckets - 1),
        count = :counters.get(counters, stage * buckets + bucket + 1),
        count > 0,
        do: [bucket, count]
  end

  ## Telemetry handlers. The track handler runs in the channel that made the call. The notify
  ## handler runs in the process that dispatches the diff. They must stay cheap.

  def handle_track(_event, %{duration: ms}, %{result: :ok}, state) do
    add(state.track, state, @track_buckets, min(ms, @track_buckets - 1), 1)
  end

  def handle_track(_event, _measurements, _metadata, state) do
    Process.put(@failed_call, true)
    add(state.track, state, @track_buckets, @track_buckets - 1, 1)
  end

  defp record_failed_call do
    state = state()
    add(state.track, state, @track_buckets, @track_buckets - 1, 1)
  end

  # Only a diff from another node counts. A diff from this node needs no replication, so it says
  # nothing about the sync between nodes.
  def handle_notify(_event, %{latency: ms}, %{origin: :remote}, state) do
    add(state.notify, state, @notify_buckets, min(ms, @notify_buckets - 1), 1)
  end

  def handle_notify(_event, _measurements, _metadata, _state), do: :ok

  # The server does not time a diff that took more than 30 s. It counts the diff as discarded, with
  # the reason `:stale`. That diff is slower than every diff with a time, so it goes into the last
  # bucket. Without it, a step with very late diffs keeps only its fast diffs and can pass.
  def handle_discarded(_event, %{count: count}, %{origin: :remote, reason: :stale}, state) do
    add(state.notify, state, @notify_buckets, @notify_buckets - 1, count)
  end

  def handle_discarded(_event, _measurements, _metadata, _state), do: :ok

  # The tracker or the publisher calls the publish function of the transport. The duration is in
  # native units.
  def handle_publish(_event, %{duration: duration}, _metadata, state) do
    stage = :atomics.get(state.stage, 1)
    us = System.convert_time_unit(duration, :native, :microsecond)
    base = stage * @rollcall_slots

    :atomics.add(state.rollcall, base + @publish_count, 1)
    :atomics.add(state.rollcall, base + @publish_total_us, us)
    put_max(state.rollcall, base + @publish_max_us, us)
  end

  # Adds `count` to a bucket of a histogram, in the stage that records now.
  defp add(histogram, state, buckets, bucket, count) do
    stage = :atomics.get(state.stage, 1)
    :counters.add(histogram, stage * buckets + bucket + 1, count)
  end

  ## Helpers

  defp sink_messages(sinks) do
    for sink <- sinks, {:message_queue_len, length} <- [Process.info(sink, :message_queue_len)], reduce: 0 do
      total -> total + length
    end
  end

  defp sink do
    receive do
      _ -> sink()
    end
  end

  defp count(stage, slot), do: :counters.add(state().ops, stage * @slot_count + slot, 1)

  defp state, do: :persistent_term.get(__MODULE__)
  defp now_us, do: System.monotonic_time(:microsecond)
end
