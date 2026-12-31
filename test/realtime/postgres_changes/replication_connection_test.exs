defmodule Realtime.PostgresChanges.ReplicationConnectionTest do
  use Realtime.PostgresChanges.AuthorizerCase, async: true

  alias Realtime.PostgresChanges.Pgoutput
  alias Realtime.PostgresChanges.ReplicationConnection
  alias Realtime.PostgresChanges.StreamBudget

  @moduletag slot: false

  setup %{conn: conn, table: table} do
    Postgrex.query!(conn, "create table public.stream_other (id serial primary key)", [])
    {{:ok, _}, _id} = subscribe(conn, table, %{"schema" => "public", "table" => "test"})
    budget = :"stream_budget_#{System.unique_integer([:positive])}"
    start_supervised!({StreamBudget, name: budget, node_bytes: 64 * 1024 * 1024, starts: 10})
    %{budget: budget, slot: "stream_test_#{System.unique_integer([:positive])}"}
  end

  defp start_stream(ctx, opts \\ []) do
    {cap, opts} = Keyword.pop(opts, :cap)

    opts =
      Keyword.merge(
        [
          tenant_id: ctx.tenant.external_id,
          slot_name: ctx.slot,
          publication: Integrations.publication(),
          subscriptions: ctx.table,
          budget: ctx.budget,
          window_ms: 0,
          status_ms: 50
        ],
        opts
      )

    :ok = StreamBudget.request_start(ctx.budget, 0)
    assert_receive :start_permit, 5_000
    {:ok, stream} = ReplicationConnection.start(self(), opts)
    StreamBudget.release_start(ctx.budget, self())
    assert_receive {:streaming, ^stream}, 5_000
    if cap != :unknown, do: send(stream, {:ack_cap, cap})
    stream
  end

  defp insert(conn, details), do: Postgrex.query!(conn, "insert into public.test (details) values ($1)", [details])

  # Replies to each batch until `n` changes arrived, returning the batches in order.
  defp batches(stream, n, acc \\ []) do
    assert_receive {:batch, ref, messages, xids, end_lsn}, 5_000
    send(stream, {:batch_done, ref})
    acc = [%{messages: messages, xids: xids, end_lsn: end_lsn, count: changes(messages)} | acc]
    if Enum.sum_by(acc, & &1.count) >= n, do: Enum.reverse(acc), else: batches(stream, n, acc)
  end

  defp changes(messages), do: Enum.count(messages, &match?(<<action, _::binary>> when action in [?I, ?U, ?D], &1))

  defp ids(batches, relid) do
    for %{messages: messages} <- batches,
        {json, %{relid: ^relid}} <- Pgoutput.decode(messages, MapSet.new([relid])),
        %{"name" => "id", "value" => id} <- Jason.decode!(Jason.encode!(json))["columns"],
        do: to_string(id)
  end

  defp confirmed_flush(conn, slot) do
    %{rows: [[lsn]]} =
      Postgrex.query!(conn, "select confirmed_flush_lsn - '0/0' from pg_replication_slots where slot_name = $1", [slot])

    Decimal.to_integer(lsn)
  end

  test "hands committed changes to subscribed tables to the worker in commit order, each part led by its relations",
       %{conn: conn} = ctx do
    stream = start_stream(ctx)
    relid = relid(conn)

    insert(conn, "1")
    Postgrex.query!(conn, "insert into public.stream_other default values", [])
    insert(conn, "2")
    insert(conn, "3")

    batches = batches(stream, 3)

    assert [%{messages: [<<?B, _::binary>>, <<?R, ^relid::32, _::binary>> | _]} | [_ | _] = later] = batches
    assert Enum.all?(later, &match?([<<?R, ^relid::32, _::binary>>, <<?B, _::binary>> | _], &1.messages))
    assert batches |> Enum.flat_map(& &1.xids) |> Enum.uniq() |> length() == 3

    for %{messages: messages} <- batches, <<action, other::32, _::binary>> <- messages, action in [?I, ?U, ?D] do
      assert other == relid
    end

    assert %{rows: rows} = Postgrex.query!(conn, "select id from public.test order by id", [])
    assert ids(batches, relid) == Enum.map(rows, fn [id] -> to_string(id) end)
  end

  test "releases the bytes of a transaction with no subscribed changes", %{conn: conn} = ctx do
    stream = start_stream(ctx)
    budget = StreamBudget.register(ctx.budget)

    Postgrex.query!(conn, "insert into public.stream_other default values", [])
    insert(conn, "subscribed")
    batches(stream, 1)

    assert eventually(fn -> StreamBudget.total(budget) == 0 end)
  end

  test "holds the slot until the worker acks a batch, and follows the server once only other tables change",
       %{conn: conn, slot: slot} = ctx do
    stream = start_stream(ctx)

    insert(conn, "held")
    assert [%{end_lsn: end_lsn}] = batches(stream, 1)
    Process.sleep(200)
    assert confirmed_flush(conn, slot) < end_lsn

    send(stream, {:ack, end_lsn})
    assert eventually(fn -> confirmed_flush(conn, slot) >= end_lsn end)

    %{rows: [[before]]} = Postgrex.query!(conn, "select pg_current_wal_lsn() - '0/0'", [])
    Postgrex.query!(conn, "insert into public.stream_other default values", [])
    assert eventually(fn -> confirmed_flush(conn, slot) > Decimal.to_integer(before) end)
    refute_received {:batch, _, _, _, _}
  end

  test "acknowledges nothing before it has a cap, and with one acknowledges what it received up to it, delivered or not",
       %{conn: conn, slot: slot} = ctx do
    stream = start_stream(ctx, cap: :unknown)
    assert :ok = ReplicationConnection.health_check(stream, 1_000)
    created = confirmed_flush(conn, slot)

    insert(conn, "delivered")
    assert [%{end_lsn: delivered}] = batches(stream, 1)
    send(stream, {:ack, delivered})
    Process.sleep(200)
    assert confirmed_flush(conn, slot) == created

    # A candidate with no other standby to follow
    send(stream, {:ack_cap, 0})
    Process.sleep(200)
    assert confirmed_flush(conn, slot) == created

    insert(conn, "held")
    assert_receive {:batch, _ref, _messages, _xids, held}, 5_000
    send(stream, {:ack_cap, held - 1})
    assert eventually(fn -> confirmed_flush(conn, slot) == held - 1 end)

    send(stream, {:ack_cap, held + 1_000_000})
    assert eventually(fn -> confirmed_flush(conn, slot) >= held end)
  end

  test "changes still buffered when the connection drops are counted as lost", %{conn: conn, slot: slot} = ctx do
    lost = attach_telemetry([:realtime, :postgres_changes, :undelivered], &(&1.tenant == ctx.tenant.external_id))
    stream = start_stream(ctx, window_ms: 60_000)
    ref = Process.monitor(stream)

    insert(conn, "buffered")
    Process.sleep(300)

    Postgrex.query!(conn, "select pg_terminate_backend(active_pid) from pg_replication_slots where slot_name = $1", [
      slot
    ])

    assert_receive {^lost, %{count: 1}, %{reason: :connection_lost}}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^stream, _reason}, 5_000
    refute_received {:batch, _, _, _, _}
  end

  for {reason, counted} <- [{{:shutdown, :max_retries_reached}, 2}, {:killed, 2}, {:shutdown, 0}] do
    test "what the connection holds when its worker stops with #{inspect(reason)} counts as #{counted} lost",
         %{conn: conn} = ctx do
      lost = attach_telemetry([:realtime, :postgres_changes, :undelivered], &(&1.tenant == ctx.tenant.external_id))
      test = self()

      {worker, _ref} =
        spawn_monitor(fn ->
          send(test, {:stream, start_stream(ctx)})
          assert_receive {:batch, _ref, _messages, _xids, _end_lsn}, 5_000
          send(test, :holding)
          receive do: ({:stop, reason} -> exit(reason))
        end)

      assert_receive {:stream, stream}, 10_000
      ref = Process.monitor(stream)

      insert(conn, "held by the worker")
      assert_receive :holding, 5_000
      insert(conn, "buffered")

      assert eventually(fn ->
               :queue.len(elem(:sys.get_state(stream), 1).state |> elem(1) |> Map.fetch!(:queue)) == 1
             end)

      send(worker, {:stop, unquote(Macro.escape(reason))})
      assert_receive {:DOWN, ^ref, :process, ^stream, _reason}, 5_000

      if unquote(counted) > 0,
        do: assert_received({^lost, %{count: unquote(counted)}, %{reason: :connection_lost}}),
        else: refute_received({^lost, _, _})
    end
  end

  test "splits a transaction larger than the buffer
 into ordered parts and pauses while one is in flight",
       %{conn: conn} = ctx do
    paused = attach_telemetry([:realtime, :postgres_changes, :stream, :paused], &(&1.tenant == ctx.tenant.external_id))
    stream = start_stream(ctx, buffer_bytes: 2_000)
    relid = relid(conn)

    Postgrex.transaction(conn, fn tx ->
      for i <- 1..60, do: insert(tx, String.duplicate("#{rem(i, 10)}", 100))
    end)

    assert_receive {:batch, ref, messages, [xid], nil}, 5_000
    count = changes(messages)
    assert_receive {^paused, _, %{reason: :buffer}}, 1_000
    refute_receive {:batch, _, _, _, _}, 200
    send(stream, {:batch_done, ref})

    parts = [%{messages: messages, xids: [xid], end_lsn: nil, count: count} | batches(stream, 60 - count)]

    assert length(parts) > 2
    assert Enum.all?(parts, &(&1.xids == [xid]))
    assert [%{end_lsn: end_lsn} | rest] = Enum.reverse(parts)
    assert is_integer(end_lsn) and Enum.all?(rest, &(&1.end_lsn == nil))
    assert Enum.all?(tl(parts), &match?([<<?R, ^relid::32, _::binary>>, <<?B, _::binary>> | _], &1.messages))

    ids = parts |> ids(relid) |> Enum.map(&String.to_integer/1)
    assert length(ids) == 60 and ids == Enum.sort(ids)
  end

  test "pauses while the node holds its byte budget and resumes once other streams release it", %{conn: conn} = ctx do
    stop_supervised!(StreamBudget)
    start_supervised!({StreamBudget, name: ctx.budget, node_bytes: 1_000, starts: 10})
    paused = attach_telemetry([:realtime, :postgres_changes, :stream, :paused], &(&1.tenant == ctx.tenant.external_id))
    test = self()

    holder =
      spawn(fn ->
        budget = StreamBudget.register(ctx.budget)
        StreamBudget.add(budget, 5_000)
        send(test, :held)
        receive do: (:release -> StreamBudget.add(budget, -5_000))
        Process.sleep(:infinity)
      end)

    assert_receive :held
    stream = start_stream(ctx)

    insert(conn, "waits")
    assert_receive {^paused, _, %{reason: :node_budget}}, 5_000
    refute_receive {:batch, _, _, _, _}, 300

    send(holder, :release)
    assert [%{count: 1}] = batches(stream, 1)
    Process.exit(holder, :kill)
  end

  test "lets only the node's number of streams create their slot at once", ctx do
    stop_supervised!(StreamBudget)
    start_supervised!({StreamBudget, name: ctx.budget, starts: 1, node_bytes: 64 * 1024 * 1024})
    test = self()

    holder =
      spawn(fn ->
        :ok = StreamBudget.request_start(ctx.budget, 0)
        assert_receive :start_permit
        send(test, :holding)
        Process.sleep(:infinity)
      end)

    assert_receive :holding
    starting = Task.async(fn -> start_stream(ctx) end)
    assert Task.yield(starting, 500) == nil

    Process.exit(holder, :kill)
    assert is_pid(Task.await(starting, 10_000))
  end
end
