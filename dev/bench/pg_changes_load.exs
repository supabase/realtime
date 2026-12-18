#!/usr/bin/env elixir
# Load test for Postgres Changes through a running Realtime (the e2e stack in test/e2e/stack).
#
# Opens --clients websockets, each a distinct authenticated user subscribed to INSERTs on the same
# table, writes rows at --rate per second for --warmup seconds and then for --duration seconds, and
# reports, for the --duration rows only, end-to-end delivery latency (write to receipt, on this
# machine's clock), delivered vs expected, and the CPU the realtime and tenant_db containers used
# meanwhile. Warmup rows are marked, clients don't count them, and the measured rows follow them
# once every warmup change is in (or two minutes have passed), so they meet a system already
# running at the rate rather than the warmup's backlog.
#
#   elixir dev/bench/pg_changes_load.exs --ws ws://127.0.0.1:PORT/realtime/v1/websocket \
#     --db postgresql://supabase_admin:postgres@127.0.0.1:PORT/postgres \
#     --scenario simple|complex|uid --clients 3000 --rate 5 --warmup 5 --duration 30 --project e2e-pg17 --label wal2json
#
# Each second gets exactly --rate rows, spread over up to ten statements, and the output reports the
# rate the writes achieved (rows over the time they took) next to the one asked for: a database that
# can't keep up shows as a lower achieved_rate, not as a quieter run.
#
# Every user belongs to one of --groups groups and every row to one group, so each change reaches
# clients / groups subscribers (with the default 5 groups, the docs' "1 message per client per
# second at 5 changes per second").
#
#   simple:  the policy compares the row's group with a claim, no lookup
#   complex: the policy looks the user up in an unindexed membership table padded with --filler rows
#   uid:     the same lookup by auth.uid(), the usual shape of a Supabase policy; needs a database
#            with Supabase's auth schema (the supabase/postgres image, or GoTrue's migrations)
#
# --tables N subscribes every client to N tables of the scenario's shape, each with its own copy of
# the policy, and spreads the same --rate of rows across them in turn.
#
# --noise N adds N single-row commits a second to public.load_noise, published but with no
# subscribers: a busy database whose commits mostly don't concern them. It runs through the warmup
# and the measured phase, and noise_rate reports the rate it achieved in the measured phase.
#
# --db-latency-ms N (and --db-jitter-ms J) delays every packet realtime sends to tenant_db by N ms
# (±J, normally distributed), so each query realtime makes pays N ms more of round trip, as with a
# database in another zone. It runs `tc netem` from a throwaway container in realtime's network
# namespace, matching only tenant_db's address, so the writes this script makes are not delayed.
# Needs the docker CLI; the rule is gone when realtime restarts, and removed when the run ends.

Mix.install([
  {:mint_web_socket, "~> 1.0"},
  {:postgrex, "~> 0.22"}
])

defmodule Load.Jwt do
  @secret "super-secret-jwt-token-with-at-least-32-characters-long"

  def sign(claims) do
    enc = &Base.url_encode64(&1, padding: false)
    body = enc.(JSON.encode!(%{alg: "HS256", typ: "JWT"})) <> "." <> enc.(JSON.encode!(claims))
    body <> "." <> enc.(:crypto.mac(:hmac, :sha256, @secret, body))
  end
end

defmodule Load.Client do
  @anon "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6ImFub24iLCJleHAiOjE5ODM4MTI5OTZ9.CRXP1A7WOeoJeXxjNni43kdQwgnWNReilDMblYTn_I0"

  # Only rows written with this payload count; the others are warmup, counted in `warmup` so the
  # measured phase starts once they are all in.
  @measured "m"
  @warmup "w"

  def start(parent, ws_url, {user, group}, tables, {stats, warmup}) do
    spawn(fn ->
      try do
        init(parent, ws_url, user, group, tables, stats, warmup)
      catch
        kind, reason -> send(parent, {:failed, {kind, reason}})
      end
    end)
  end

  defp init(parent, ws_url, user, group, tables, stats, warmup) do
    uri = URI.parse(ws_url)
    {:ok, conn} = Mint.HTTP.connect(:http, uri.host, uri.port, protocols: [:http1])
    path = uri.path <> "?apikey=#{@anon}&vsn=1.0.0"
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, [])
    {conn, status, headers} = await_upgrade(conn, ref, nil, nil)
    {:ok, conn, ws} = Mint.WebSocket.new(conn, ref, status, headers)

    token =
      Load.Jwt.sign(%{
        role: "authenticated",
        sub: user,
        grp: group,
        iss: "supabase-demo",
        exp: System.os_time(:second) + 7200
      })

    join = %{
      topic: "realtime:load-#{user}",
      event: "phx_join",
      ref: "1",
      join_ref: "1",
      payload: %{
        access_token: token,
        config: %{postgres_changes: for(t <- tables, do: %{event: "INSERT", schema: "public", table: t})}
      }
    }

    {conn, ws} = push(conn, ref, ws, join)
    Process.send_after(self(), :heartbeat, 20_000)
    loop(%{conn: conn, ref: ref, ws: ws, parent: parent, stats: stats, warmup: warmup, group: group, ready: false})
  end

  defp await_upgrade(conn, ref, status, headers) do
    receive do
      message ->
        {:ok, conn, responses} = Mint.WebSocket.stream(conn, message)

        {status, headers, done} =
          Enum.reduce(responses, {status, headers, false}, fn
            {:status, ^ref, s}, {_, h, d} -> {s, h, d}
            {:headers, ^ref, h}, {s, _, d} -> {s, h, d}
            {:done, ^ref}, {s, h, _} -> {s, h, true}
            _, acc -> acc
          end)

        if done, do: {conn, status, headers}, else: await_upgrade(conn, ref, status, headers)
    after
      60_000 -> exit(:upgrade_timeout)
    end
  end

  defp push(conn, ref, ws, message) do
    {:ok, ws, data} = Mint.WebSocket.encode(ws, {:text, JSON.encode!(message)})
    {:ok, conn} = Mint.WebSocket.stream_request_body(conn, ref, data)
    {conn, ws}
  end

  defp loop(state) do
    receive do
      :heartbeat ->
        {conn, ws} =
          push(state.conn, state.ref, state.ws, %{topic: "phoenix", event: "heartbeat", payload: %{}, ref: "hb"})

        Process.send_after(self(), :heartbeat, 20_000)
        loop(%{state | conn: conn, ws: ws})

      message ->
        case Mint.WebSocket.stream(state.conn, message) do
          {:ok, conn, responses} ->
            state = %{state | conn: conn}

            state =
              Enum.reduce(responses, state, fn
                {:data, _ref, data}, state ->
                  {:ok, ws, frames} = Mint.WebSocket.decode(state.ws, data)
                  Enum.reduce(frames, %{state | ws: ws}, &frame/2)

                _, state ->
                  state
              end)

            loop(state)

          {:error, _conn, reason, _} ->
            send(state.parent, {:closed, reason})

          :unknown ->
            loop(state)
        end
    end
  end

  defp frame({:text, text}, state) do
    now = System.os_time(:microsecond)

    case JSON.decode!(text) do
      %{
        "event" => "postgres_changes",
        "payload" => %{"data" => %{"record" => %{"sent_at" => sent_at, "payload" => @measured}}}
      } ->
        :ets.insert(state.stats, {make_ref(), now - sent_at})
        state

      %{"event" => "postgres_changes", "payload" => %{"data" => %{"record" => %{"payload" => @warmup}}}} ->
        :counters.add(state.warmup, 1, 1)
        state

      %{"event" => "postgres_changes"} ->
        state

      %{"event" => "system", "payload" => %{"status" => "ok", "extension" => "postgres_changes"}}
      when not state.ready ->
        send(state.parent, {:ready, self(), state.group})
        %{state | ready: true}

      %{"event" => "system", "payload" => %{"status" => "error"} = payload} ->
        send(state.parent, {:error, payload["message"]})
        state

      %{"event" => "phx_reply", "payload" => %{"status" => "error"} = payload} ->
        send(state.parent, {:error, inspect(payload["response"])})
        state

      _ ->
        state
    end
  end

  defp frame({:ping, data}, state) do
    {:ok, ws, bin} = Mint.WebSocket.encode(state.ws, {:pong, data})
    {:ok, conn} = Mint.WebSocket.stream_request_body(state.conn, state.ref, bin)
    %{state | conn: conn, ws: ws}
  end

  defp frame({:close, code, reason}, state) do
    send(state.parent, {:closed, {code, reason}})
    state
  end

  defp frame(_frame, state), do: state
end

defmodule Load do
  def run(argv) do
    {opts, _} =
      OptionParser.parse!(argv,
        strict: [
          ws: :string,
          db: :string,
          scenario: :string,
          clients: :integer,
          rate: :integer,
          warmup: :integer,
          duration: :integer,
          groups: :integer,
          filler: :integer,
          noise: :integer,
          join_rate: :integer,
          project: :string,
          label: :string,
          db_latency_ms: :integer,
          db_jitter_ms: :integer,
          tables: :integer,
          setup_only: :boolean
        ]
      )

    scenario = Keyword.get(opts, :scenario, "simple")
    clients = Keyword.get(opts, :clients, 100)
    rate = Keyword.get(opts, :rate, 5)
    warmup = Keyword.get(opts, :warmup, 5)
    duration = Keyword.get(opts, :duration, 30)

    if rate < 1 or duration < 1 or warmup < 0,
      do: raise("--rate and --duration must be positive, --warmup not negative")

    groups = Keyword.get(opts, :groups, 5)
    filler = Keyword.get(opts, :filler, 10_000)
    join_rate = Keyword.get(opts, :join_rate, 500)
    base = "load_#{scenario}"
    tables = [base | for(i <- 2..Keyword.get(opts, :tables, 1)//1, do: "#{base}_#{i}")]

    db = connect(Keyword.fetch!(opts, :db))
    setup(db, scenario)
    setup_extra(db, scenario, tl(tables))
    if opts[:setup_only], do: System.halt(0)

    users = for i <- 1..clients, do: {uuid(), rem(i, groups)}
    prepare(db, scenario, users, filler)
    for t <- tl(tables), do: Postgrex.query!(db, "truncate public.#{t}", [])

    project = Keyword.get(opts, :project, "e2e-pg17")
    db_latency_ms = Keyword.get(opts, :db_latency_ms, 0)
    db_jitter_ms = Keyword.get(opts, :db_jitter_ms, 0)
    add_db_latency(project, db_latency_ms, db_jitter_ms)

    stats = :ets.new(:latencies, [:public, :duplicate_bag, write_concurrency: true])
    warmup_received = :counters.new(1, [:write_concurrency])
    parent = self()
    join_started = System.monotonic_time(:millisecond)

    # Joins are spread over time at --join-rate per second, in 10 batches a second.
    users
    |> Enum.chunk_every(max(div(join_rate, 10), 1))
    |> Enum.each(fn chunk ->
      Enum.each(chunk, &Load.Client.start(parent, opts[:ws], &1, tables, {stats, warmup_received}))
      Process.sleep(100)
    end)

    {members, errors} = await_ready(clients, System.monotonic_time(:millisecond) + 300_000, %{}, %{})
    ready = members |> Map.values() |> Enum.sum()
    join_ms = System.monotonic_time(:millisecond) - join_started
    IO.puts(:stderr, "#{ready}/#{clients} subscribed in #{join_ms}ms #{inspect(errors)}")
    Process.sleep(3_000)

    noise = Keyword.get(opts, :noise, 0)

    start_noise = fn seconds ->
      if noise > 0, do: Task.async(fn -> noise(connect(Keyword.fetch!(opts, :db)), noise, seconds) end)
    end

    if warmup > 0 do
      warmup_noise = start_noise.(warmup)
      {warmup_sent, warmup_ms} = write(db, tables, groups, rate, warmup, "w")
      if warmup_noise, do: Task.await(warmup_noise, :infinity)
      warmup_expected = expected(warmup_sent, members)
      received = fn -> :counters.get(warmup_received, 1) end
      warmup_drained_ms = drain(received, warmup_expected, System.monotonic_time(:millisecond), 120_000)

      IO.puts(
        :stderr,
        "warmup: #{warmup}s at #{rate}/s took #{warmup_ms}ms, #{received.()} of #{warmup_expected} " <>
          "changes in after #{warmup_drained_ms}ms more"
      )
    end

    cpu = start_cpu_sampler(project)
    noise_task = start_noise.(duration)
    {sent_by_group, write_ms} = write(db, tables, groups, rate, duration, "m")
    {noise_sent, noise_ms} = if noise_task, do: Task.await(noise_task, :infinity), else: {0, 0}
    sent = sent_by_group |> Map.values() |> Enum.sum()
    expected = expected(sent_by_group, members)
    drained_ms = drain(fn -> :ets.info(stats, :size) end, expected, System.monotonic_time(:millisecond), 120_000)
    {realtime_cpu, db_cpu} = stop_cpu_sampler(cpu)
    remove_db_latency(project, db_latency_ms)
    errors = collect_errors(errors)

    latencies = :ets.select(stats, [{{:_, :"$1"}, [], [:"$1"]}]) |> Enum.sort()
    received = length(latencies)
    pct = fn p -> if received > 0, do: Enum.at(latencies, min(received - 1, trunc(received * p))) / 1000, else: 0 end

    result = %{
      label: opts[:label],
      noise: noise,
      scenario: scenario,
      tables: length(tables),
      db_latency_ms: db_latency_ms,
      db_jitter_ms: db_jitter_ms,
      clients: ready,
      join_ms: join_ms,
      rate: rate,
      achieved_rate: per_second(sent, write_ms),
      noise_rate: per_second(noise_sent, noise_ms),
      warmup_s: warmup,
      duration_s: duration,
      write_ms: write_ms,
      sent: sent,
      expected: expected,
      received: received,
      delivered_per_s: per_second(received, write_ms + drained_ms),
      delivered_pct: if(expected > 0, do: Float.round(received * 100 / expected, 1), else: 0),
      p50_ms: pct.(0.50),
      p95_ms: pct.(0.95),
      p99_ms: pct.(0.99),
      max_ms: if(received > 0, do: List.last(latencies) / 1000, else: 0),
      drain_ms: drained_ms,
      realtime_cpu_pct: realtime_cpu,
      tenant_db_cpu_pct: db_cpu,
      errors: errors
    }

    IO.puts(JSON.encode!(result))
    System.halt(0)
  end

  defp per_second(_count, 0), do: 0.0
  defp per_second(count, ms), do: Float.round(count * 1000 / ms, 2)

  defp connect(url) do
    uri = URI.parse(url)
    [user, pass] = String.split(uri.userinfo, ":", parts: 2)

    {:ok, db} =
      Postgrex.start_link(
        hostname: uri.host,
        port: uri.port,
        username: user,
        password: pass,
        database: String.trim_leading(uri.path, "/"),
        pool_size: 4,
        timeout: 120_000
      )

    db
  end

  defp setup(db, scenario) do
    claim = "(current_setting('request.jwt.claims', true)::jsonb"

    for table <- ~w(load_simple load_complex load_uid),
        sql <- [
          "create table if not exists public.#{table} (id bigserial primary key, grp int not null, sent_at bigint not null, payload text)",
          "alter table public.#{table} enable row level security"
        ],
        do: Postgrex.query!(db, sql, [])

    for sql <- [
          "create table if not exists public.load_members (user_id uuid not null, grp int not null, note text)",
          "create table if not exists public.load_noise (id bigserial primary key, payload text)",
          "grant select on public.load_simple, public.load_complex, public.load_uid, public.load_members to authenticated",
          "drop policy if exists load_simple_grp on public.load_simple",
          "create policy load_simple_grp on public.load_simple for select to authenticated using (grp = #{claim} ->> 'grp')::int)",
          "drop policy if exists load_complex_member on public.load_complex",
          """
          create policy load_complex_member on public.load_complex for select to authenticated using (
            exists (select 1 from public.load_members m
                    where m.grp = load_complex.grp and m.user_id = #{claim} ->> 'sub')::uuid)
          )
          """,
          """
          do $$ declare t text; begin
            foreach t in array array['load_simple', 'load_complex', 'load_uid', 'load_noise'] loop
              if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
                execute format('alter publication supabase_realtime add table public.%I', t);
              end if;
            end loop;
          end $$
          """
        ],
        do: Postgrex.query!(db, sql, [])

    if scenario == "uid" do
      case Postgrex.query!(db, "select to_regprocedure('auth.uid()') is not null", []) do
        %{rows: [[true]]} -> :ok
        _ -> raise "auth.uid() is missing: the uid scenario needs Supabase's auth schema"
      end

      Postgrex.query!(db, "drop policy if exists load_uid_member on public.load_uid", [])

      Postgrex.query!(
        db,
        """
        create policy load_uid_member on public.load_uid for select to authenticated using (
          exists (select 1 from public.load_members m where m.grp = load_uid.grp and m.user_id = auth.uid())
        )
        """,
        []
      )
    end
  end

  defp prepare(db, scenario, users, filler) do
    Postgrex.query!(db, "truncate public.load_#{scenario}", [])

    if scenario in ["complex", "uid"] do
      Postgrex.query!(db, "truncate public.load_members", [])

      Postgrex.query!(
        db,
        "insert into public.load_members (user_id, grp, note) select gen_random_uuid(), (random() * 1000)::int + 1000, 'filler' from generate_series(1, $1)",
        [filler]
      )

      users
      |> Enum.chunk_every(5000)
      |> Enum.each(fn chunk ->
        Postgrex.query!(
          db,
          "insert into public.load_members (user_id, grp, note) select u::uuid, g, 'member' from unnest($1::text[], $2::int[]) as t(u, g)",
          [Enum.map(chunk, &elem(&1, 0)), Enum.map(chunk, &elem(&1, 1))]
        )
      end)

      Postgrex.query!(db, "analyze public.load_members", [])
    end
  end

  # The subscribed clients of each group: only they count towards the deliveries expected.
  defp await_ready(clients, deadline, members, errors) do
    if members |> Map.values() |> Enum.sum() == clients do
      {members, errors}
    else
      receive do
        {:ready, _pid, group} ->
          await_ready(clients, deadline, Map.update(members, group, 1, &(&1 + 1)), errors)

        {kind, reason} when kind in [:error, :failed, :closed] ->
          await_ready(clients, deadline, members, tally(errors, kind, reason))
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {members, errors}
      end
    end
  end

  defp collect_errors(errors) do
    receive do
      {kind, reason} when kind in [:error, :failed, :closed] -> collect_errors(tally(errors, kind, reason))
    after
      0 -> errors
    end
  end

  defp tally(errors, kind, reason) do
    key = "#{kind}: #{reason |> inspect() |> String.slice(0, 120)}"
    Map.update(errors, key, 1, &(&1 + 1))
  end

  # Runs `fun.(tick, count)` on up to `max_tps` ticks a second for `duration` seconds, `per_second`
  # items a second in all: tick n gets the items up to its share of the rate, so a rate that
  # doesn't divide by the ticks still adds up to exactly `per_second` each second. Each tick is due
  # at its own offset from the start, so rounding never drifts. A tick that runs late is not made up
  # by skipping others: every item still goes, and the run takes longer. Returns the accumulator
  # and how long the run took, in ms, never less than `duration` seconds.
  defp paced(per_second, max_tps, duration, acc, fun) do
    tps = min(per_second, max_tps)
    start = System.monotonic_time(:millisecond)

    acc =
      Enum.reduce(0..(duration * tps - 1), acc, fn tick, acc ->
        count = div((tick + 1) * per_second, tps) - div(tick * per_second, tps)
        acc = fun.(count, acc)
        wait = start + div((tick + 1) * 1000, tps) - System.monotonic_time(:millisecond)
        if wait > 0, do: Process.sleep(wait)
        acc
      end)

    {acc, System.monotonic_time(:millisecond) - start}
  end

  # Up to ten ticks a second, each inserting its rows, every row in a random group and with
  # `payload` marking its phase. Rows go to the tables in turn, one statement per table a tick.
  # Returns the rows sent per group and how long it took.
  defp write(db, tables, groups, rate, duration, payload) do
    n = length(tables)

    {{sent, _next}, ms} =
      paced(rate, 10, duration, {%{}, 0}, fn count, {sent, next} ->
        rows = for i <- 0..(count - 1)//1, do: {Enum.at(tables, rem(next + i, n)), :rand.uniform(groups) - 1}
        at = System.os_time(:microsecond)

        for {table, grps} <- Enum.group_by(rows, &elem(&1, 0), &elem(&1, 1)) do
          Postgrex.query!(
            db,
            "insert into public.#{table} (grp, sent_at, payload) select g, $2, $3::text from unnest($1::int[]) g",
            [grps, at, payload]
          )
        end

        {Enum.reduce(rows, sent, fn {_t, g}, acc -> Map.update(acc, g, 1, &(&1 + 1)) end), next + count}
      end)

    {sent, ms}
  end

  # More tables of the scenario's shape, each with its own copy of the scenario's policy.
  defp setup_extra(db, scenario, tables) do
    claim = "(current_setting('request.jwt.claims', true)::jsonb"

    for table <- tables do
      policy =
        case scenario do
          "simple" ->
            "(grp = #{claim} ->> 'grp')::int)"

          "complex" ->
            "(exists (select 1 from public.load_members m where m.grp = #{table}.grp and m.user_id = #{claim} ->> 'sub')::uuid))"

          "uid" ->
            "(exists (select 1 from public.load_members m where m.grp = #{table}.grp and m.user_id = auth.uid()))"
        end

      for sql <- [
            "create table if not exists public.#{table} (id bigserial primary key, grp int not null, sent_at bigint not null, payload text)",
            "alter table public.#{table} enable row level security",
            "grant select on public.#{table} to authenticated",
            "drop policy if exists #{table}_policy on public.#{table}",
            "create policy #{table}_policy on public.#{table} for select to authenticated using #{policy}",
            """
            do $$ begin
              if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = '#{table}') then
                execute 'alter publication supabase_realtime add table public.#{table}';
              end if;
            end $$
            """
          ],
          do: Postgrex.query!(db, sql, [])
    end
  end

  # `per_second` single-row commits a second to a published table nobody subscribes to: a busy
  # database whose commits mostly don't concern the subscribers. Returns how many it made and how
  # long they took.
  defp noise(db, per_second, duration) do
    paced(per_second, 100, duration, 0, fn count, sent ->
      for _ <- 1..count//1, do: Postgrex.query!(db, "insert into public.load_noise (payload) values ('n')", [])
      sent + count
    end)
  end

  # Every subscriber of a row's group gets it.
  defp expected(sent_by_group, members),
    do: Enum.reduce(sent_by_group, 0, fn {g, n}, acc -> acc + n * Map.get(members, g, 0) end)

  defp drain(received, expected, started, limit) do
    elapsed = System.monotonic_time(:millisecond) - started

    cond do
      received.() >= expected -> elapsed
      elapsed > limit -> elapsed
      true -> Process.sleep(200) && drain(received, expected, started, limit)
    end
  end

  defp add_db_latency(_project, 0, _jitter_ms), do: :ok

  defp add_db_latency(project, latency_ms, jitter_ms) do
    jitter = if jitter_ms > 0, do: " #{jitter_ms}ms distribution normal", else: ""

    out =
      netem(project, """
      db=$(getent hosts tenant_db | awk '{print $1; exit}')
      [ -n "$db" ] || { echo "tenant_db does not resolve from realtime" >&2; exit 1; }
      tc qdisc del dev eth0 root 2>/dev/null || true
      tc qdisc add dev eth0 root handle 1: prio bands 3 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
      tc qdisc add dev eth0 parent 1:3 handle 30: netem delay #{latency_ms}ms#{jitter}
      tc filter add dev eth0 parent 1: protocol ip u32 match ip dst "$db"/32 flowid 1:3
      ping -c 5 -q "$db" | tail -1
      """)

    IO.puts(:stderr, "realtime -> tenant_db with #{latency_ms}ms added: #{String.trim(out)}")
  end

  defp remove_db_latency(_project, 0), do: :ok
  defp remove_db_latency(project, _latency_ms), do: netem(project, "tc qdisc del dev eth0 root 2>/dev/null || true")

  defp netem(project, script) do
    args = [
      "run",
      "--rm",
      "--network",
      "container:#{project}-realtime-1",
      "--cap-add",
      "NET_ADMIN",
      "alpine:3.22",
      "sh",
      "-ec",
      "apk add -q iproute2 >/dev/null\n" <> script
    ]

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {out, 0} -> out
      {out, status} -> raise "tc netem failed (#{status}): #{out}"
    end
  end

  defp start_cpu_sampler(project) do
    spawn(fn ->
      sample = fn ->
        {out, 0} =
          System.cmd("docker", [
            "stats",
            "--no-stream",
            "--format",
            "{{.Name}} {{.CPUPerc}}",
            "#{project}-realtime-1",
            "#{project}-tenant_db-1"
          ])

        for line <- String.split(out, "\n", trim: true), into: %{} do
          [name, cpu] = String.split(line, " ")

          {if(String.contains?(name, "realtime"), do: :realtime, else: :db),
           String.trim_trailing(cpu, "%") |> Float.parse() |> elem(0)}
        end
      end

      loop = fn loop, acc ->
        receive do
          {:stop, from} -> send(from, {:cpu, acc})
        after
          0 -> loop.(loop, [sample.() | acc])
        end
      end

      loop.(loop, [])
    end)
  end

  defp stop_cpu_sampler(pid) do
    send(pid, {:stop, self()})

    receive do
      {:cpu, samples} ->
        avg = fn key ->
          values = for s <- samples, v = s[key], v != nil, do: v
          if values == [], do: 0.0, else: Float.round(Enum.sum(values) / length(values), 1)
        end

        {avg.(:realtime), avg.(:db)}
    after
      30_000 -> {0.0, 0.0}
    end
  end

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e]) |> to_string()
  end
end

Load.run(System.argv())
