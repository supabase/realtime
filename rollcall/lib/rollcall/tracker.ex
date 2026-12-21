defmodule Rollcall.Tracker do
  @moduledoc """
  The process that holds the entries of one scope on this node.

  The tracker holds the local entries, a monitor on each process that tracks an
  entry, a version counter, an incarnation, a record for each peer
  node and the view. It exchanges heartbeats with the trackers of the same scope
  on other nodes.

  ## Process monitoring

  The tracker always monitors a process that has an entry. The monitor tells
  the tracker to remove the entries when the process exits.

  A track call with the option `link: true` also links the tracker to the
  process. A tracker crash then stops the process, so an entry never outlives
  its tracker. The tracker unlinks the process when the process has no entry
  left. A later track call without the option does not unlink the process.

  Without the option, a tracker crash leaves the process running and the
  entries of the node are lost until each process tracks again.

  ## Peers

  The tracker keeps one `Rollcall.Tracker.Peer` for each node that sent it a
  message. The key is `node(origin)`, where `origin` is the pid of the sending
  tracker. Two origins on one node share one record, so a restarted tracker
  replaces the entries of its old run.

  A tick counts one quiet period for each record. A message from the peer, of
  any kind, resets the count. A record that reaches the silence threshold is
  deleted, and its entries leave. A crashed peer sends no goodbye, and the
  threshold is how the tracker finds out.

  Set the threshold with the `:silence_threshold` option of `start_link/1`. The
  value is a number of ticks. The default is 10. With the default heartbeat
  period of 1500 ms, a silent peer is purged after 15 seconds.

  ## Transport

  The tracker sends and receives through a transport. See `Rollcall.Transport`.
  The `:transport` option of `start_link/1` is `{module, opts}`. The default is
  `{Rollcall.Transport.Null, []}`.

  ## Publisher

  Each tracker starts one `Rollcall.Tracker.Publisher`. The tracker writes each
  change to the view, then sends the change to the publisher. The publisher
  calls `c:Rollcall.Transport.publish/3` once for each partition of the change.

  The fan-out to the subscribers of a large partition takes a long time. The
  publisher does it in its own process, so the fan-out does not delay the
  calls, the ticks or the peer messages of the tracker. The publisher handles
  the changes in the order that the tracker sent them.

  The tracker and the publisher stop together. The publisher links to the
  tracker, so a crash of the publisher stops the tracker. The publisher also
  monitors the tracker. A linked process that does not trap exits ignores the
  exit reason `:normal`, and the tracker stops with `:normal` when its grace
  period ends.

  The publisher has the process label `{:rollcall_publisher, scope}`.

  ## Heartbeat

  A tick sends one heartbeat to the peers and counts one quiet period for each
  peer record. The first heartbeat after the tracker starts is a snapshot of
  `local`. Each later heartbeat is a diff: the net change since the previous
  heartbeat. An entry that joined and left in that time is not in the diff. A
  diff with no entry is the keepalive. The `:heartbeat_period_in_ms` option of
  `start_link/1` sets the time between ticks, in milliseconds. The default is 1500. 

  A tracker that stops sends a goodbye from `terminate/2`. The tracker traps
  exits, so a supervisor shutdown also reaches `terminate/2`. The goodbye is a
  snapshot with no entries, and a peer clears its replica when it arrives.

  ## Requests

  A peer is behind when a diff arrives that the tracker cannot apply. A tick
  sends a request to the node of each peer that is behind. The tracker sends the
  request again in each tick until a snapshot of the peer clears the flag. A lost
  request needs no extra state.

  The request goes through `c:Rollcall.Transport.send_to/3`. The tracker does not
  wait for a reply. The reply arrives as a snapshot message, and the snapshot
  rule of the peer applies it in the same way as a heartbeat snapshot.

  A tracker that receives a request replies at once with a snapshot of `local` at
  the current stamp. It sends the reply to the node of the requester. It replies
  also when it holds no record for that node, and it creates no record. A reply
  does not count as a heartbeat.

  A tracker also broadcasts a request to the trackers of its scope when it
  starts. Each peer replies as it does for any request, and it sets `replied` 
  for the new tracker. The new tracker holds the state of each peer after one 
  round trip. It does not wait for the first heartbeat of the peer. 

  A tick that sends a diff also sends a snapshot to each peer whose reply is
  newer than the last heartbeat and older than the current version. The diff
  does not apply to that peer. The snapshot has the current stamp. It goes to
  that peer only.

  ## Grace period

  A stop of a tracker costs work on every node. The tracker sends a goodbye
  snapshot. The next tracker has a new incarnation, so each peer replaces its
  replica. The new tracker has no peers. It broadcasts a hello, and each peer
  replies with a snapshot. A scope that loses its last process and gets a new
  process soon after pays this cost on each cycle.

  The tracker waits for a grace period before it stops. It starts a timer when
  it holds no entry. A `track` cancels the timer. When the timer expires, the
  tracker asks the transport with `c:Rollcall.Transport.active?/1`. The
  tracker stops when the transport is not active. It starts the timer again
  when the transport is active. A transport that does not implement the
  callback is not active.

  The tracker holds the entries of its peers. A node that has listeners and no
  entry of its own needs them. A stop would leave the listeners with no state
  and no diffs.

  The cost of the wait is an idle tracker. It still sends a heartbeat in each
  period. The best length depends on the heartbeat period.

  Set the length of the period with the `:empty_grace_in_ms` option of
  `start_link/1`, in milliseconds. The default is 5000.

  ## Trace points

  The tracker emits these trace points. The tracker emits the events of the
  goodbye and of a reply before it sends the message. The event of the receive
  then follows the event of the send in the trace. A heartbeat or a request
  of a tick can be traced after the send, because the events of a tick come
  before the receive of any message of that tick.

    * `:rollcall_tracker_joined` - the tracker joined its scope through the
      transport. The event has the keys `scope` and `origin`. The tracker emits
      it before `:rollcall_tracker_started`.
    * `:rollcall_tracker_started` - the tracker started.
    * `:rollcall_tracker_empty` - the tracker holds no entry, and the timer of
      the grace period started.
    * `:rollcall_tracker_stopped` - the timer expired. The tracker stops after
      the event.
    * `:rollcall_tracker_heartbeat_sent` - a tick sent a heartbeat. The event has
      the keys `scope`, `origin`, `kind`, `incarnation` and `version`. `kind` is
      `:snapshot` or `:diff`. A snapshot has the key `refs`: the refs of the
      entries in the message. A diff has the keys `from`, `joins` and `leaves`.
      `from` is the version of the previous heartbeat. `joins` and `leaves` list
      the refs.
    * `:rollcall_tracker_goodbye_sent` - the tracker sent the goodbye. The event
      has the keys `scope`, `origin`, `incarnation` and `version`. The `version`
      is the version of the goodbye message.
    * `:rollcall_tracker_request_sent` - a tick sent a request to a peer that is
      behind. The event has the keys `scope` and `node`. The tracker emits one
      event for each request.
    * `:rollcall_tracker_reply_sent` - the tracker sent a snapshot to one peer,
      as the reply to a request or as a targeted snapshot in a tick. The event
      has the keys `scope`, `node`, `incarnation`, `version`, `refs` and
      `trigger`. `node` is the node of the peer. `incarnation` and `version`
      are the stamp of the snapshot. `refs`
      lists the refs of the entries in the snapshot. `trigger` is `:request`
      for a reply to a request and `:tick` for a targeted snapshot.
    * `:rollcall_tracker_track` - a `track` call changed `local`. The event has
      the keys `pid`, `partition`, `key`, `version`, `joins` and `leaves`. The
      `version` is the version after the call. `joins` and `leaves` are lists of
      refs.
    * `:rollcall_tracker_untrack` - an `untrack` call. The event has the same
      keys as the track event. When no entry matches, `joins` and `leaves` are
      empty, and the `version` does not change.
    * `:rollcall_tracker_pid_down` - a process that tracked entries exited. The
      event has the key `pid`. The tracker emits the event after it removed the
      entries of the process.
    * `:rollcall_tracker_peer_message` - a message reached a peer record. A
      request from an unknown node emits no event. The event has the keys
      `node`, `kind`, `incarnation`, `version`, `joins`, `leaves` and `behind`.
      `kind`, `incarnation` and `version` describe the message. A request has
      no stamp, so its `incarnation` and `version` are `nil`. `joins` and
      `leaves` are the refs
      that the message added to the replica and removed from it.
    * `:rollcall_tracker_peer_purged` - a tick deleted a peer record. The event
      has the keys `node`, `joins` and `leaves`. `joins` is empty. `leaves` holds
      the refs of the entries of the peer.
    * `:rollcall_tracker_message_dropped` - the tracker dropped a message and
      changed nothing. The event has the keys `message_scope`, `node` and
      `reason`. The reason is `:wrong_scope` or `:local_origin`.

  Use the functions in `Rollcall`. Do not call this module directly.
  """

  use GenServer, restart: :temporary
  use Snabbkaffex, only: :trace
  alias Rollcall.Metrics
  alias Rollcall.Tracker.Changes
  alias Rollcall.Tracker.CommittedChanges
  alias Rollcall.Tracker.Local
  alias Rollcall.Tracker.Messages
  alias Rollcall.Tracker.Peer
  alias Rollcall.Tracker.Publisher
  alias Rollcall.Tracker.State
  alias Rollcall.Tracker.View

  @max_retries 3
  @default_call_timeout :timer.seconds(5)
  @default_empty_grace_in_ms :timer.seconds(5)
  # Default to sending a heartbeat every 1.5 seconds
  @default_heartbeat_period_in_ms 1500
  # this how many heartbeat period before we assume a peer is dead
  @default_silence_threshold 10
  @default_transport {Rollcall.Transport.Null, []}
  @publisher_max_entries 1000

  @init_options [:transport, :heartbeat_period_in_ms, :silence_threshold, :empty_grace_in_ms]

  # The exit reasons of a call when no tracker runs, or when the tracker stops
  # before it replies.
  @gone [:noproc, :normal, :shutdown]

  @type transport :: {module(), keyword()}

  @type init_options :: [
          silence_threshold: pos_integer(),
          transport: transport(),
          heartbeat_period_in_ms: pos_integer() | :manual,
          empty_grace_in_ms: non_neg_integer(),
          name: Rollcall.name()
        ]

  @doc """
  Tracks an entry in the tracker for `scope`, and returns the ref of the entry.

  The function starts a tracker when none runs. A tracker can also stop between
  the lookup and the call, for example when its grace period ends. A tracker
  that stopped handled no part of the message, so the function starts a new
  tracker and sends the message again.

  The function sends the message again at most #{@max_retries} times. The limit
  stops an endless loop when a tracker exits without a reply. After the limit,
  the function exits with the reason of the last failure.

  The option `:timeout` sets the milliseconds that the function waits for the
  reply. The default is #{@default_call_timeout}. The function exits with
  `{:timeout, _}` when the tracker does not reply in time.

  The option `:link` links the tracker to `pid`. The default is `false`. See
  "Process monitoring" in the module documentation.
  """
  @spec track(
          Rollcall.name(),
          Rollcall.scope(),
          pid(),
          Rollcall.partition(),
          Rollcall.key(),
          Rollcall.meta(),
          Keyword.t()
        ) ::
          {:ok, Rollcall.ref()} | {:error, term()}
  def track(name, scope, pid, partition, key, meta, opts \\ []) when is_pid(pid) and is_map(meta) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout)

    call_or_start(name, scope, {:track, pid, partition, key, meta, opts}, timeout, @max_retries)
  end

  # Calls the tracker for `scope`. Starts a tracker and sends the message again
  # when none runs, at most `retries` times.
  defp call_or_start(name, scope, message, timeout, retries) do
    GenServer.call(via(name, scope), message, timeout)
  catch
    :exit, {reason, _} = caught when reason in @gone ->
      if retries == 0, do: exit(caught)

      case start(name, scope) do
        :ok -> call_or_start(name, scope, message, timeout, retries - 1)
        error -> error
      end
  end

  @doc """
  Starts the tracker for `scope` in the instance `name`.

  Returns `:ok` also when a tracker runs already. Call `Rollcall.ensure_started/2`
  instead. It does not start a child when a tracker runs.
  """
  @spec start(Rollcall.name(), Rollcall.scope()) :: :ok | {:error, term()}
  def start(name, scope) do
    # The options of the library, stored in the registry by `Rollcall.start_link/1`.
    {:ok, opts} = Registry.meta(name, :tracker_options)
    {:ok, tracker_supervisor} = Registry.meta(name, :tracker_supervisor)

    case DynamicSupervisor.start_child(tracker_supervisor, {__MODULE__, {scope, Keyword.put(opts, :name, name)}}) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Removes the entry of `pid` for `key` in `partition` from the tracker for
  `scope`.

  Returns `:ok`. The function also returns `:ok` when no tracker runs, or when
  the tracker stops before it replies. A tracker that stops takes its entries
  with it, so a second attempt would find nothing to remove.

  The function does not start a tracker. A tracker that starts only to find
  nothing to remove would stop again after the grace period.

  The option `:timeout` works as it does for `track/7`.
  """
  @spec untrack(Rollcall.name(), Rollcall.scope(), pid(), Rollcall.partition(), Rollcall.key(), Keyword.t()) :: :ok
  def untrack(name, scope, pid, partition, key, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_call_timeout)

    call_if_running(name, scope, {:untrack, pid, partition, key}, timeout, :ok)
  end

  # Calls the tracker for `scope`. Returns `default` when no tracker runs, when
  # the tracker stops before it replies, or when the instance does not run.
  defp call_if_running(name, scope, message, timeout, default) do
    case lookup(name, scope) do
      [{pid, _}] -> GenServer.call(pid, message, timeout)
      [] -> default
    end
  catch
    :exit, {reason, _} when reason in @gone -> default
  end

  # `Registry.lookup/2` raises `ArgumentError` when the Registry does not exist.
  defp lookup(name, scope) do
    Registry.lookup(name, scope)
  rescue
    ArgumentError -> []
  end

  @doc """
  Returns the state of the tracker for `scope`, or `nil` when no tracker runs.

  The state is a map with the keys `scope`, `version`, `incarnation`, `local`
  and `peers`. The value of `local` is a `Rollcall.Tracker.Local` set. The value
  of `peers` maps each peer node to its `Rollcall.Tracker.Peer`.

  The map holds the fields that have a meaning outside the process. The timer
  and the monitors stay private, so a change to them does not break a caller.

  The function does not start a tracker. Use it in tests and for debugging.
  """
  @spec get_state(Rollcall.name(), Rollcall.scope()) :: State.view() | nil
  def get_state(name, scope) do
    call_if_running(name, scope, :get_state, @default_call_timeout, nil)
  end

  @doc """
  Returns the names of the scopes that have a running tracker on this node.

  The function skips a tracker that has exited. The Registry removes the entry
  of an exited process after a short delay.
  """
  @spec scopes(Rollcall.name()) :: [Rollcall.scope()]
  def scopes(name) do
    name
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {_, pid} -> Process.alive?(pid) end)
    |> Enum.map(fn {scope, _} -> scope end)
  end

  @doc """
  Returns the usage of the views of the running trackers. See `Rollcall.usage/2`.
  """
  @spec usage(Rollcall.name(), Rollcall.usage_buckets()) :: Rollcall.usage()
  def usage(name, usage_buckets) do
    empty = %{
      scope_count: 0,
      partition_count: 0,
      entry_count_buckets: Map.new([:infinity | usage_buckets], &{&1, 0})
    }

    name
    |> views()
    |> Enum.reduce(empty, fn view, usage -> add_view(usage, View.partition_counts(view), usage_buckets) end)
  end

  # The Registry holds `nil` for a tracker that has not made its view yet. It removes the entry of an
  # exited tracker after a short delay.
  defp views(name) do
    name
    |> Registry.select([{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {pid, view} -> view != nil and Process.alive?(pid) end)
    |> Enum.map(fn {_pid, view} -> view end)
  end

  defp add_view(usage, partition_counts, _usage_buckets) when map_size(partition_counts) == 0, do: usage

  defp add_view(usage, partition_counts, usage_buckets) do
    buckets =
      Enum.reduce(partition_counts, usage.entry_count_buckets, fn {_partition, count}, buckets ->
        Map.update!(buckets, bucket_for(count, usage_buckets), &(&1 + 1))
      end)

    %{
      usage
      | scope_count: usage.scope_count + 1,
        partition_count: usage.partition_count + map_size(partition_counts),
        entry_count_buckets: buckets
    }
  end

  defp bucket_for(count, usage_buckets), do: Enum.find(usage_buckets, :infinity, &(count <= &1))

  @doc """
  Returns the refs of the entries in the view of `scope`, by partition. See
  `Rollcall.refs/2`.
  """
  @spec refs(Rollcall.name(), Rollcall.scope()) :: %{Rollcall.partition() => [Rollcall.ref()]}
  def refs(name, scope) do
    with_view(name, scope, fn view -> View.refs(view) end, %{})
  end

  @doc """
  Returns the refs of the entries in `partition` of the view of `scope`. See
  `Rollcall.refs/3`.
  """
  @spec refs(Rollcall.name(), Rollcall.scope(), Rollcall.partition()) :: [Rollcall.ref()]
  def refs(name, scope, partition) do
    with_view(name, scope, fn view -> View.refs(view, partition) end)
  end

  @doc """
  Returns every entry in the view of `scope`. See `Rollcall.state/2`.
  """
  @spec state(Rollcall.name(), Rollcall.scope()) :: [Rollcall.partitioned_entry()]
  def state(name, scope) do
    with_view(name, scope, fn view -> View.entries(view) end)
  end

  @doc """
  Returns the entries in `partition` of the view of `scope`. See
  `Rollcall.state/3`.
  """
  @spec state(Rollcall.name(), Rollcall.scope(), Rollcall.partition()) :: [Rollcall.entry()]
  def state(name, scope, partition) do
    with_view(name, scope, fn view -> View.entries(view, partition) end)
  end

  defp with_view(name, scope, fun, default \\ []) do
    case lookup(name, scope) do
      [{_tracker, nil}] -> default
      [{_tracker, view}] -> fun.(view)
      _ -> default
    end
  end

  @doc """
  Starts the tracker for `scope` and registers it in the instance's registry.

  The argument is `{scope, opts}`. The option `:name` is required. It is the
  name of the instance of Rollcall, and the tracker registers in the registry
  of that instance.

  The option `:silence_threshold` sets the number of ticks without a message
  after which the tracker deletes a peer record. The default is 10.

  The option `:transport` is `{module, opts}`. It sets the transport. The
  default is the Null transport.

  The option `:heartbeat_period_in_ms` is the time between ticks in milliseconds,
  or `:manual`. The default is 1500.

  The option `:empty_grace_in_ms` is the time in milliseconds that the tracker
  waits with no entry before it stops. The default is 5000.

  Returns `{:ok, pid}`. Returns `{:error, {:already_started, pid}}` when a
  tracker runs for `scope`. 
  """
  @spec start_link({Rollcall.scope(), init_options()}) :: GenServer.on_start()
  def start_link({scope, opts}) do
    GenServer.start_link(__MODULE__, {scope, opts}, name: via(Keyword.fetch!(opts, :name), scope))
  end

  @doc """
  Returns the pid of the tracker for `scope`, or `nil` when no tracker runs.
  """
  @spec whereis(Rollcall.name(), Rollcall.scope()) :: pid() | nil
  def whereis(name, scope) do
    GenServer.whereis(via(name, scope))
  end

  @doc """
  Returns the `:via` name that registers the tracker for `scope`.
  """
  @spec via(Rollcall.name(), Rollcall.scope()) :: {:via, Registry, {Rollcall.name(), Rollcall.scope()}}
  def via(name, scope) do
    {:via, Registry, {name, scope}}
  end

  @doc """
  Returns the option keys that `Rollcall.start_link/1` accepts, except `:name`.
  """
  @spec init_options() :: [atom()]
  def init_options do
    @init_options
  end

  @impl true
  @spec init({Rollcall.scope(), keyword()}) :: {:ok, State.t(), {:continue, :hello}}
  def init({scope, opts}) do
    Process.set_label({:rollcall_tracker, scope})

    {transport_module, transport_opts} = Keyword.get(opts, :transport, @default_transport)
    {:ok, transport_state} = transport_module.init(scope, transport_opts)

    heartbeat_period = Keyword.get(opts, :heartbeat_period_in_ms, @default_heartbeat_period_in_ms)
    publisher_window = if heartbeat_period == :manual, do: -1, else: div(heartbeat_period, 10)

    {:ok, publisher} =
      Publisher.start_link(%{
        scope: scope,
        tracker: self(),
        transport_module: transport_module,
        transport_state: transport_state,
        window_ms: publisher_window,
        max_entries: @publisher_max_entries
      })

    tp(:rollcall_tracker_joined, %{scope: scope, origin: self()})

    view = View.new()

    {_new, _old} = Registry.update_value(Keyword.fetch!(opts, :name), scope, fn _ -> view end)

    {:reductions, reductions} = Process.info(self(), :reductions)

    state = %State{
      scope: scope,
      incarnation: System.monotonic_time(:nanosecond),
      local: Local.new(),
      view: view,
      empty_grace_in_ms: Keyword.get(opts, :empty_grace_in_ms, @default_empty_grace_in_ms),
      silence_threshold: Keyword.get(opts, :silence_threshold, @default_silence_threshold),
      heartbeat_period_in_ms: heartbeat_period,
      transport_module: transport_module,
      transport_state: transport_state,
      publisher: publisher,
      reductions: reductions,
      changes_since_last_tick: Changes.new()
    }

    # Trap exists in this process so we get terminate/2 callbacks and can send goodbye messages
    Process.flag(:trap_exit, true)

    tp(:rollcall_tracker_started, %{scope: scope})

    state =
      state
      |> schedule_heartbeat()
      |> start_empty_timer()

    :telemetry.execute(Metrics.tracker_start(), %{}, %{scope: scope})

    {:ok, state, {:continue, :hello}}
  end

  # The messages that `track/7`, `untrack/5` and `get_state/2` send.
  @typep call_message ::
           :get_state
           | {:track, pid(), Rollcall.partition(), Rollcall.key(), Rollcall.meta(), Keyword.t()}
           | {:untrack, pid(), Rollcall.partition(), Rollcall.key()}

  @impl true
  @spec handle_call(call_message(), GenServer.from(), State.t()) ::
          {:reply, {:ok, Rollcall.ref()} | :ok | State.view(), State.t()}
  def handle_call(:get_state, _from, state) do
    {:reply, State.inspect_view(state), state}
  end

  def handle_call({:track, pid, partition, key, meta, opts}, _from, state) do
    ref = Keyword.get(opts, :ref) || random_ref()

    {changes, local} = Local.track(state.local, pid, partition, key, meta, ref)
    committed = View.write(state.view, changes)

    state =
      state
      |> State.apply_changes(local, changes)
      |> publish_changes(committed, :local)
      |> cancel_empty_timer()
      |> watch_pid(pid, Keyword.get(opts, :link, false))

    tp(
      :rollcall_tracker_track,
      %{
        scope: state.scope,
        pid: pid,
        partition: partition,
        key: key,
        version: state.version,
        joins: Changes.join_refs(changes),
        leaves: Changes.leave_refs(changes)
      },
      ignore_side_effects: true
    )

    {:reply, {:ok, ref}, state}
  end

  def handle_call({:untrack, pid, partition, key}, _from, state) do
    {changes, local} = Local.untrack(state.local, pid, partition, key)
    committed = View.write(state.view, changes)

    state =
      state
      |> State.apply_changes(local, changes)
      |> publish_changes(committed, :local)
      |> maybe_unwatch(pid)
      |> start_empty_timer()

    tp(
      :rollcall_tracker_untrack,
      %{
        scope: state.scope,
        pid: pid,
        partition: partition,
        key: key,
        version: state.version,
        joins: Changes.join_refs(changes),
        leaves: Changes.leave_refs(changes)
      },
      ignore_side_effects: true
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_continue(:hello, state) do
    :ok = state.transport_module.broadcast(state.transport_state, Messages.request(self()))

    {:noreply, state}
  end

  @impl true
  @spec handle_info(term(), State.t()) :: {:noreply, State.t()} | {:stop, :normal, State.t()}
  def handle_info({:timeout, ref, :empty_timeout}, %{empty_timer: ref} = state) do
    if Local.empty?(state.local) do
      if transport_active?(state) do
        {:noreply, start_empty_timer(%{state | empty_timer: nil})}
      else
        tp(:rollcall_tracker_stopped, %{scope: state.scope})

        {:stop, :normal, state}
      end
    else
      tp(:rollcall_tracker_stop_skipped, %{scope: state.scope})

      {:noreply, %{state | empty_timer: nil}}
    end
  end

  def handle_info({:EXIT, publisher, reason}, %{publisher: publisher} = state) do
    {:stop, reason, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {changes, local} = Local.untrack_pid(state.local, pid)
    committed = View.write(state.view, changes)

    state =
      state
      |> State.apply_changes(local, changes)
      |> publish_changes(committed, :local)
      |> remove_monitor(pid)
      |> start_empty_timer()

    tp(:rollcall_tracker_pid_down, %{scope: state.scope, pid: pid})

    {:noreply, state}
  end

  def handle_info(:tick, state) do
    {
      :noreply,
      state
      |> send_targeted_snapshots()
      |> send_heartbeat()
      |> tick_purge_and_request_snapshots_for_peers()
      |> schedule_heartbeat()
      |> emit_usage_metrics()
    }
  end

  # In this catch all handle_info, we see if the message was a message from one
  # of the peers in the cluster. This is done by attempting to unwrap it using the
  # the transport. If successful, we'll process it, otherwise we ignore it.
  def handle_info(msg, state) do
    case state.transport_module.unwrap(state.transport_state, msg) do
      {:ok, scope, msg} ->
        cond do
          # Drop invalid messages
          not Messages.message?(msg) ->
            {:noreply, drop_message(state, :malformed, scope, nil)}

          scope != state.scope ->
            {:noreply, drop_message(state, :wrong_scope, scope, Messages.origin_node(msg))}

          Messages.origin_node(msg) == node() ->
            {:noreply, drop_message(state, :local_origin, state.scope, node())}

          # When we get a request we immediately reply with a snapshot.
          # We then apply it to a peer if it exists, to treat a request
          # as "Proof of Life"
          Messages.kind(msg) == :request ->
            origin = Messages.origin_node(msg)

            state = send_snapshot(state, origin)

            case apply_to_peer(state, origin, State.peer(state, origin), msg) do
              {state, _} -> {:noreply, state}
            end

          # Valid, non-request message from the same scope
          true ->
            origin = Messages.origin_node(msg)

            case apply_to_peer(state, origin, State.peer(state, origin), msg) do
              {state, nil} -> {:noreply, state}
              {state, committed} -> {:noreply, publish_changes(state, committed, :peer)}
            end
        end

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def terminate(reason, state) do
    # When terminating we send a goodbye message, which is an empty snapshot.
    #
    # We need to bump the version on a goodbye to make sure any peer holding our current
    # state applies the goodbye.
    stamp = State.goodbye_stamp(state)
    {:stamp, incarnation, goodbye_version} = stamp
    snapshot = Messages.snapshot(self(), stamp, [])

    :telemetry.execute(Metrics.tracker_stop(), %{}, %{scope: state.scope, reason: reason})

    tp(:rollcall_tracker_goodbye_sent, %{
      scope: state.scope,
      origin: self(),
      incarnation: incarnation,
      version: goodbye_version
    })

    :ok = state.transport_module.broadcast(state.transport_state, snapshot)
  end

  # A request carries no state, so a request from an unknown node doesn't create a peer
  defp apply_to_peer(state, _node, nil, {:request, _origin}), do: {state, nil}

  defp apply_to_peer(state, node, nil, msg) do
    measure_peer_apply(
      fn ->
        {peer, changes} = Peer.new(msg)
        put_peer(state, node, peer, changes, msg)
      end,
      state.scope,
      node,
      Messages.kind(msg)
    )
  end

  defp apply_to_peer(state, node, %Peer{} = peer, msg) do
    measure_peer_apply(
      fn ->
        {peer, changes} = Peer.apply(peer, msg)
        put_peer(state, node, peer, changes, msg)
      end,
      state.scope,
      node,
      Messages.kind(msg)
    )
  end

  defp measure_peer_apply(f, scope, node, kind) do
    {duration, result} = :timer.tc(f, :native)

    :telemetry.execute(
      Metrics.tracker_heartbeat_apply(),
      %{duration: duration},
      %{scope: scope, node: node, kind: kind}
    )

    result
  end

  defp drop_message(state, reason, message_scope, origin_node) do
    tp(:rollcall_tracker_message_dropped, %{
      scope: state.scope,
      message_scope: message_scope,
      node: origin_node,
      reason: reason
    })

    state
  end

  @spec put_peer(State.t(), node(), Peer.t(), Changes.t(), Messages.t()) :: {State.t(), CommittedChanges.t()}
  defp put_peer(state, node, peer, changes, msg) do
    # Only the trace point reads msg. A build without trace points compiles it out.
    _ = msg

    tp(
      :rollcall_tracker_peer_message,
      %{
        scope: state.scope,
        node: node,
        kind: Messages.kind(msg),
        incarnation: Messages.incarnation(msg),
        version: Messages.version(msg),
        joins: Changes.join_refs(changes),
        leaves: Changes.leave_refs(changes),
        behind: Peer.behind?(peer)
      },
      ignore_side_effects: true
    )

    state = State.put_peer(state, node, peer)

    {state,
     if Changes.empty?(changes) do
       nil
     else
       View.write(state.view, changes)
     end}
  end

  defp tick_purge_and_request_snapshots_for_peers(%State{} = state) do
    {peers, overdue_count, max_silent_ticks, behind_nodes} =
      Enum.reduce(state.peers, {%{}, 0, 0, []}, fn
        {node, peer}, {kept, overdue_count, max_silent_ticks, behind_nodes} = acc ->
          case Peer.tick(peer, state.silence_threshold) do
            {:keep, peer} ->
              {
                Map.put(kept, node, peer),
                if(Peer.overdue?(peer), do: overdue_count + 1, else: overdue_count),
                if(Peer.empty?(peer), do: max_silent_ticks, else: max(max_silent_ticks, peer.silent_ticks)),
                if(Peer.behind?(peer), do: [node | behind_nodes], else: behind_nodes)
              }

            {:purge, changes} ->
              committed = View.write(state.view, changes)
              publish_changes(state, committed, :purge)

              tp(
                :rollcall_tracker_peer_purged,
                %{
                  scope: state.scope,
                  node: node,
                  joins: Changes.join_refs(changes),
                  leaves: Changes.leave_refs(changes)
                },
                ignore_side_effects: true
              )

              purge_count = length(Changes.leaves(changes))

              :telemetry.execute(
                Metrics.tracker_peer_purge(),
                %{entries: purge_count},
                %{node: node, scope: state.scope, stale: purge_count > 0}
              )

              acc
          end
      end)

    emit_peer_metric(state, peers, overdue_count, max_silent_ticks)

    send_requests_for_behind_nodes(%{state | peers: peers}, behind_nodes)
  end

  defp emit_peer_metric(state, peers, overdue_count, max_silent_ticks) do
    :telemetry.execute(
      Metrics.tracker_peers(),
      %{
        count: map_size(peers),
        overdue_count: overdue_count,
        max_silent_ticks: max_silent_ticks
      },
      %{
        scope: state.scope
      }
    )
  end

  defp emit_usage_metrics(state) do
    {:memory, process_bytes} = Process.info(self(), :memory)
    {:memory, publisher_bytes} = Process.info(state.publisher, :memory)
    {:reductions, reductions} = Process.info(self(), :reductions)

    :telemetry.execute(
      Metrics.tracker_usage(),
      %{
        entries: :ets.info(state.view, :size),
        process_bytes: process_bytes,
        publisher_bytes: publisher_bytes,
        ets_bytes: :ets.info(state.view, :memory) * :erlang.system_info(:wordsize),
        reductions: reductions - state.reductions
      },
      %{scope: state.scope}
    )

    %{state | reductions: reductions}
  end

  defp transport_active?(state) do
    function_exported?(state.transport_module, :active?, 1) and
      state.transport_module.active?(state.transport_state)
  end

  defp publish_changes(state, %CommittedChanges{joins: [], leaves: []}, _source), do: state

  defp publish_changes(state, %CommittedChanges{} = committed, source) do
    Publisher.publish_changes(state.publisher, committed, source)

    state
  end

  defp send_targeted_snapshots(%State{replied: replied} = state) when map_size(replied) == 0, do: state

  defp send_targeted_snapshots(%State{replied: replied, last_tick_version: last_tick_version, version: now} = state) do
    for {node, replied_version} <- replied, replied_version > last_tick_version and replied_version < now do
      send_snapshot(state, node, trigger: :tick)
    end

    state
  end

  defp send_heartbeat(%State{} = state) do
    kind = choose_heartbeat_kind(state)

    {duration, entry_count} = :timer.tc(fn -> do_send_heartbeat(state, kind) end, :native)

    :telemetry.execute(Metrics.tracker_heartbeat_send(), %{duration: duration, entries: entry_count}, %{
      scope: state.scope,
      kind: kind
    })

    State.heartbeat_sent(state)
  end

  defp choose_heartbeat_kind(%State{} = state) do
    if is_nil(state.last_tick_version) do
      :snapshot
    else
      :diff
    end
  end

  defp do_send_heartbeat(%State{} = state, :snapshot) do
    local_ids = Local.ids(state.local)
    snapshot_entries = View.fetch(state.view, local_ids)

    snapshot = Messages.snapshot(self(), State.current_stamp(state), snapshot_entries)

    :ok = state.transport_module.broadcast(state.transport_state, snapshot)

    tp(
      :rollcall_tracker_heartbeat_sent,
      %{
        scope: state.scope,
        origin: self(),
        kind: :snapshot,
        incarnation: state.incarnation,
        version: state.version,
        refs: Enum.map(Local.ids(state.local), &elem(&1, 1))
      },
      ignore_side_effects: true
    )

    length(snapshot_entries)
  end

  defp do_send_heartbeat(%State{changes_since_last_tick: changes} = state, :diff) do
    joins = Changes.joins(changes)
    leaves = Changes.leave_refs(changes)

    diff = Messages.diff(self(), State.current_stamp(state), state.last_tick_version, joins, leaves)

    :ok = state.transport_module.broadcast(state.transport_state, diff)

    tp(
      :rollcall_tracker_heartbeat_sent,
      %{
        scope: state.scope,
        origin: self(),
        kind: :diff,
        incarnation: state.incarnation,
        from: state.last_tick_version,
        version: state.version,
        joins: Changes.join_refs(changes),
        leaves: Changes.leave_refs(changes)
      },
      ignore_side_effects: true
    )

    length(joins) + length(leaves)
  end

  defp send_snapshot(%State{local: local} = state, destination, opts \\ []) do
    {duration, entry_count} =
      :timer.tc(
        fn ->
          snapshot_entries = View.fetch(state.view, Local.ids(local))
          snapshot = Messages.snapshot(self(), State.current_stamp(state), snapshot_entries)

          tp(
            :rollcall_tracker_reply_sent,
            %{
              scope: state.scope,
              node: destination,
              incarnation: state.incarnation,
              version: state.version,
              refs: Enum.map(Local.ids(state.local), &elem(&1, 1)),
              trigger: Keyword.get(opts, :trigger, :request)
            },
            ignore_side_effects: true
          )

          # This is fire and forget, we ignore the result of sending the snapshot,
          # if the peer didn't get it they'll ask again.
          state.transport_module.send_to(state.transport_state, destination, snapshot)

          length(snapshot_entries)
        end,
        :native
      )

    :telemetry.execute(Metrics.tracker_reply_send(), %{duration: duration, entries: entry_count}, %{
      scope: state.scope,
      node: destination,
      trigger: Keyword.get(opts, :trigger, :request)
    })

    %{state | replied: Map.put(state.replied, destination, state.version)}
  end

  defp send_requests_for_behind_nodes(%State{scope: scope} = state, behind_nodes) do
    for node <- behind_nodes do
      state.transport_module.send_to(state.transport_state, node, Messages.request(self()))

      :telemetry.execute(Metrics.tracker_request_send(), %{}, %{scope: scope, node: node})

      tp(:rollcall_tracker_request_sent, %{scope: scope, node: node})
    end

    state
  end

  defp schedule_heartbeat(%State{heartbeat_period_in_ms: :manual} = state), do: state

  defp schedule_heartbeat(%State{heartbeat_period_in_ms: heartbeat_period_in_ms} = state) do
    Process.send_after(self(), :tick, heartbeat_period_in_ms)

    state
  end

  defp start_empty_timer(%{empty_timer: nil} = state) do
    if Local.empty?(state.local) do
      tp(:rollcall_tracker_empty, %{scope: state.scope})

      %{state | empty_timer: :erlang.start_timer(state.empty_grace_in_ms, self(), :empty_timeout)}
    else
      state
    end
  end

  defp start_empty_timer(state), do: state

  defp cancel_empty_timer(%{empty_timer: nil} = state), do: state

  defp cancel_empty_timer(%{empty_timer: ref} = state) do
    :erlang.cancel_timer(ref)
    %{state | empty_timer: nil}
  end

  # Handles watching pids to update tracker state when a process ends
  #
  # The tracker always monitors the pid. The monitor is the only way the tracker
  # finds out that the pid exited, so one clause handles that case.
  #
  # The tracker links to the pid only when `link?` is set. A tracker crash then
  # stops the pid, as it does with Phoenix.Presence. Without the link, a tracker
  # crash leaves the pid running.
  defp watch_pid(state, pid, link?) do
    tracking? = Local.tracks?(state.local, pid)

    if tracking? and link?, do: Process.link(pid)

    if tracking? and !Map.has_key?(state.monitors, pid) do
      %{state | monitors: Map.put(state.monitors, pid, Process.monitor(pid))}
    else
      state
    end
  end

  defp maybe_unwatch(state, pid) do
    if Local.tracks?(state.local, pid) do
      state
    else
      Process.unlink(pid)
      remove_monitor(state, pid)
    end
  end

  defp remove_monitor(state, pid) do
    case Map.pop(state.monitors, pid) do
      {nil, _monitors} ->
        state

      {ref, monitors} ->
        Process.demonitor(ref, [:flush])
        %{state | monitors: monitors}
    end
  end

  defp random_ref do
    binary = <<
      System.system_time(:nanosecond)::64,
      :erlang.phash2({node(), self()})::16,
      :erlang.unique_integer()::16
    >>

    Base.url_encode64(binary)
  end
end
