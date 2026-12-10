defmodule Rollcall.NetworkHelpers do
  @moduledoc """
  Starts trackers that exchange messages through `Rollcall.Transport.InMemory`.

  `start_node/4` starts a tracker on a fake node. Its timer is off, so a test
  sends the ticks. Each fake node has its own instance of the library, so
  several trackers of one scope run in one VM. The tests talk to a tracker by
  pid.

  A test can also act as a peer. `join_probe/3` joins the test process to the
  network. `receive_message/2` returns the next message that a tracker sent to
  the probe. `send_from_probe/2` sends a message to the trackers. A test can use
  one probe.
  """

  import ExUnit.Assertions

  use Snabbkaffex, only: :trace

  alias Rollcall.Tracker
  alias Rollcall.Tracker.State
  alias Rollcall.Transport.InMemory
  alias Rollcall.Transport.InMemory.Network

  @doc "Starts a network under the test supervisor."
  @spec start_network() :: pid()
  def start_network, do: ExUnit.Callbacks.start_supervised!(Network)

  @doc """
  Starts an instance of the library and a tracker for `scope` in it, on the
  fake node `node`, under the test supervisor. Each call starts a new instance.

  `opts` are options of `Rollcall.Tracker.start_link/1`. They replace the
  defaults: the in-memory transport on `network` and `heartbeat_period_in_ms: :manual`.
  The option `:id` sets the id of the tracker child, for a test that starts a
  second tracker for one node.

  A tracker broadcasts a request when it starts. See `Rollcall.Tracker`. The
  function waits for the request, and then removes it from the mailbox of the
  caller, so a probe of the test does not receive it. The option
  `flush_hello: false` keeps the request in the mailbox. This option is not an
  option of the tracker.
  """
  @spec start_node(Rollcall.scope(), pid(), node(), keyword()) :: pid()
  def start_node(scope, network, node, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, {scope, node})
    {flush_hello, opts} = Keyword.pop(opts, :flush_hello, true)
    name = Rollcall.Case.unique_name()

    opts =
      Keyword.merge(
        [
          name: name,
          transport: {InMemory, network: network, node: node},
          heartbeat_period_in_ms: :manual
        ],
        opts
      )

    ExUnit.Callbacks.start_supervised!(Supervisor.child_spec({Rollcall, name: name}, id: {:instance, id}))
    tracker = ExUnit.Callbacks.start_supervised!(Supervisor.child_spec({Tracker, {scope, opts}}, id: id))

    if flush_hello do
      sync(tracker)
      flush_requests()
    end

    tracker
  end

  # Removes each request that the in-memory network delivered to the test process.
  defp flush_requests do
    receive do
      {:in_memory, _scope, _node, {:request, _origin}} -> flush_requests()
    after
      0 -> :ok
    end
  end

  @doc "Stops the supervised tracker with `id`, as a supervisor shutdown does."
  @spec stop_node(term()) :: :ok
  def stop_node(id), do: ExUnit.Callbacks.stop_supervised!(id)

  @doc "Kills `tracker` and waits until it is dead. The tracker runs no callback."
  @spec kill_node(pid()) :: :ok
  def kill_node(tracker) do
    tp(:rollcall_test_kill, %{tracker: tracker})
    ref = Process.monitor(tracker)
    Process.exit(tracker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^tracker, :killed}
    :ok
  end

  @doc """
  Starts a process that stands for a client, and returns its pid. The process
  is killed when the test ends.
  """
  @spec start_client() :: pid()
  def start_client do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  @doc "Tracks an entry in `tracker`, and returns the ref. `opts` are the options of `Rollcall.track/7`."
  @spec track(pid(), pid(), Rollcall.partition(), Rollcall.key(), Rollcall.meta(), Keyword.t()) :: Rollcall.ref()
  def track(tracker, client, partition, key, meta \\ %{}, opts \\ []) do
    {:ok, ref} = GenServer.call(tracker, {:track, client, partition, key, meta, opts})
    ref
  end

  @doc "Removes the entry of `client` for `key` in `partition` from `tracker`."
  @spec untrack(pid(), pid(), Rollcall.partition(), Rollcall.key()) :: :ok
  def untrack(tracker, client, partition, key) do
    :ok = GenServer.call(tracker, {:untrack, client, partition, key})
  end

  @doc "Returns the state of `tracker`, in the shape of `Rollcall.Tracker.get_state/2`."
  @spec tracker_state(pid()) :: State.view()
  def tracker_state(tracker), do: GenServer.call(tracker, :get_state)

  @doc "Returns the peer record of `tracker` for `node`, or `nil`."
  @spec peer(pid(), node()) :: Rollcall.Tracker.Peer.t() | nil
  def peer(tracker, node), do: tracker |> tracker_state() |> Map.fetch!(:peers) |> Map.get(node)

  @doc "Sends `:tick` to `tracker` and waits until the tracker handled it."
  @spec tick(pid(), pos_integer()) :: :ok
  def tick(tracker, times \\ 1) do
    for _ <- 1..times, do: send(tracker, :tick)
    sync(tracker)
  end

  @doc """
  Runs one heartbeat period for `trackers`, then waits until the network is quiet.

  The function emits the trace point `:rollcall_test_round`, which marks the
  start of the period. Each tracker handles its `:tick` before any message that
  another tracker sends during the period. This is the tick of the model: all
  timers fire, and no delivery happens in between.

  Use it in the trace replay scenarios. `tick/2` ticks one tracker only.
  """
  @spec tick_round([pid()]) :: :ok
  def tick_round(trackers) do
    Enum.each(trackers, &:sys.suspend/1)
    tp(:rollcall_test_round, %{})
    Enum.each(trackers, &send(&1, :tick))
    Enum.each(trackers, &:sys.resume/1)
    quiesce(trackers)
  end

  @doc """
  Like `tick_round/1`. The function also runs `fun` while `tracker` is between its
  tick and the messages of the other trackers.

  `fun` is a call to `tracker`, for example a track. The tracker handles the call
  after its tick and before any message that another tracker sends in the period.
  Use it for a change that happens after the tick and before the reply to a request.
  """
  @spec tick_round_with([pid()], pid(), (-> term())) :: :ok
  def tick_round_with(trackers, tracker, fun) do
    others = trackers -- [tracker]

    Enum.each(trackers, &:sys.suspend/1)
    tp(:rollcall_test_round, %{})
    send(tracker, :tick)
    task = Task.async(fun)
    wait_for_queue(tracker, 2)
    Enum.each(others, &send(&1, :tick))
    Enum.each(others, &:sys.resume/1)
    Enum.each(others, &sync/1)
    :sys.resume(tracker)
    Task.await(task)
    quiesce(trackers)
  end

  defp wait_for_queue(tracker, length) do
    {:message_queue_len, current} = Process.info(tracker, :message_queue_len)

    if current < length do
      Process.sleep(1)
      wait_for_queue(tracker, length)
    end
  end

  @doc """
  Returns when `trackers` have handled every message, including the replies that
  the handling sent.
  """
  @spec quiesce([pid()]) :: :ok
  def quiesce(trackers) do
    Enum.each(trackers, &sync/1)
    Enum.each(trackers, &:sys.suspend/1)

    pending? =
      Enum.any?(trackers, fn tracker ->
        {:message_queue_len, length} = Process.info(tracker, :message_queue_len)
        length > 0
      end)

    Enum.each(trackers, &:sys.resume/1)

    if pending?, do: quiesce(trackers), else: :ok
  end

  @doc "Returns after `tracker` handled every message that reached it before the call."
  @spec sync(pid()) :: :ok
  def sync(tracker) do
    :sys.get_state(tracker)
    :ok
  end

  @doc "Joins the test process to `scope` on `network` as the fake node `node`. Returns the transport state."
  @spec join_probe(pid(), Rollcall.scope(), node()) :: term()
  def join_probe(network, scope, node) do
    {:ok, transport} = InMemory.init(scope, network: network, node: node)
    transport
  end

  @doc """
  Subscribes the test process to the diffs that the tracker on `node` publishes
  for `partition` of `scope`.
  """
  @spec subscribe(pid(), Rollcall.scope(), node(), Rollcall.partition()) :: :ok
  def subscribe(network, scope, node, partition) do
    Network.subscribe(network, node, scope, partition, self())
  end

  @doc """
  Returns the next diff that a tracker published for `partition`. Fails the test
  after `timeout` milliseconds.
  """
  @spec receive_diff(Rollcall.partition(), timeout()) :: Rollcall.partition_diff()
  def receive_diff(partition, timeout \\ 1_000) do
    receive do
      {:rollcall_diff, _scope, ^partition, diff} -> diff
    after
      timeout -> flunk("No diff for the partition #{inspect(partition)} within #{timeout} ms")
    end
  end

  @doc "Sends `message` from the probe to the trackers of its scope."
  @spec send_from_probe(term(), term()) :: :ok
  def send_from_probe(probe, message), do: InMemory.broadcast(probe, message)

  @doc """
  Returns the next message that a tracker sent to the probe. The origin of the
  message is on the node of the sender. Fails the test after `timeout`
  milliseconds.
  """
  @spec receive_message(term(), timeout()) :: term()
  def receive_message(probe, timeout \\ 1_000) do
    receive do
      {:in_memory, _, _, _} = raw ->
        {:ok, _scope, message} = InMemory.unwrap(probe, raw)
        message
    after
      timeout -> flunk("No message from a tracker within #{timeout} ms")
    end
  end

  @doc """
  Returns the next `count` messages that a tracker sent to the probe, sorted by
  the kind of the message. Use it when the order of the messages is not defined.
  """
  @spec receive_messages_by_kind(term(), pos_integer()) :: [term()]
  def receive_messages_by_kind(probe, count) do
    for(_ <- 1..count, do: receive_message(probe))
    |> Enum.sort_by(&elem(&1, 0))
  end
end
