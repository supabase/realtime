# Measures how realtime.list_changes builds the wal2json `add-tables` option.
#
# Two ways to escape each published table name:
#
#     current: realtime.quote_wal2json(format('%I.%I', schemaname, tablename)::regclass)
#     direct:  realtime.wal2json_escape_identifier(schemaname::text) || '.' ||
#                realtime.wal2json_escape_identifier(tablename::text)
#
# `current` casts the names to regclass and looks them up again in pg_class and pg_namespace.
# `direct` escapes the names that pg_publication_tables already returns. The script copies the
# migrated realtime.list_changes twice, once per expression, so both jobs run the same body from the
# checked-out revision whichever expression it ships. Before it measures, it asserts that both
# expressions produce the same `add-tables` string for awkward names (escaped characters, mixed
# case, partitions, schema publications, a renamed table).
#
#     mise task run db-start
#     mix run --no-start dev/bench/list_changes_add_tables.exs
#
# Reads DB_HOST / DB_PORT / DB_NAME / DB_USER / DB_PASSWORD, defaulting to the tenant database
# that db-start brings up. The connecting role needs CREATEDB.
# BENCH_TIME sets the seconds measured per scenario (default 10).

alias Realtime.Repo
alias Realtime.Tenants.Migrations

{:ok, _} = Application.ensure_all_started(:ecto_sql)

# Migration DDL is logged at :info and buries the results.
Logger.configure(level: :warning)

conn_opts = [
  hostname: System.get_env("DB_HOST", "127.0.0.1"),
  port: System.get_env("DB_PORT", "5433") |> String.to_integer(),
  database: System.get_env("DB_NAME", "postgres"),
  username: System.get_env("DB_USER", "supabase_admin"),
  password: System.get_env("DB_PASSWORD", "postgres")
]

bench_time = System.get_env("BENCH_TIME", "10") |> String.to_integer()
scratch = "realtime_bench_#{System.system_time(:second)}"
publication = "bench_publication"
max_tables = 200

current_expr = "realtime.quote_wal2json(format('%I.%I', schemaname, tablename)::regclass)"

direct_expr =
  "realtime.wal2json_escape_identifier(schemaname::text) || '.' || " <>
    "realtime.wal2json_escape_identifier(tablename::text)"

admin! = fn query ->
  {:ok, conn} = Postgrex.start_link(Keyword.put(conn_opts, :backoff_type, :stop))
  {:ok, _} = Postgrex.query(conn, query, [])
  GenServer.stop(conn)
end

admin!.(~s(CREATE DATABASE "#{scratch}"))

try do
  scratch_opts = Keyword.put(conn_opts, :database, scratch)

  Repo.with_dynamic_repo(Keyword.merge(scratch_opts, pool_size: 2, backoff_type: :stop), fn repo ->
    Repo.query!(~s(CREATE SCHEMA realtime AUTHORIZATION "supabase_admin"), [], dynamic_repo: repo)
    Repo.query!(~s(GRANT ALL ON SCHEMA realtime TO "supabase_realtime_admin"), [], dynamic_repo: repo)

    Ecto.Migrator.run(Repo, Migrations.migrations(), :up,
      all: true,
      prefix: "realtime",
      dynamic_repo: repo,
      timeout: 120_000
    )
  end)

  {:ok, conn} = Postgrex.start_link(Keyword.put(scratch_opts, :backoff_type, :stop))
  {:ok, writer} = Postgrex.start_link(Keyword.put(scratch_opts, :backoff_type, :stop))

  # One copy of the migrated function per expression, named list_changes_<variant>.
  %Postgrex.Result{rows: [[definition]]} =
    Postgrex.query!(
      conn,
      "SELECT pg_get_functiondef('realtime.list_changes(name, name, integer, integer)'::regprocedure)",
      []
    )

  add_tables_arg = ~r/string_agg\(\s*(.*?),\s*','\s*\)/s

  unless Regex.match?(add_tables_arg, definition) do
    raise "realtime.list_changes no longer builds add-tables with string_agg; update this script"
  end

  for {variant, expr} <- [current: current_expr, direct: direct_expr] do
    definition
    |> String.replace("realtime.list_changes(", "realtime.list_changes_#{variant}(", global: false)
    |> then(&Regex.replace(add_tables_arg, &1, "string_agg(#{expr}, ',')", global: false))
    |> then(&Postgrex.query!(conn, &1, []))
  end

  # Equivalence: both expressions must give the same add-tables string for the same publication.
  add_tables = fn expr, pub ->
    %Postgrex.Result{rows: [[value]]} =
      Postgrex.query!(
        conn,
        """
        SELECT coalesce(string_agg(#{expr}, ',' ORDER BY schemaname, tablename), '')
        FROM pg_publication_tables WHERE pubname = $1
        """,
        [pub]
      )

    value
  end

  assert_same! = fn label, pub ->
    current = add_tables.(current_expr, pub)
    direct = add_tables.(direct_expr, pub)

    if current != direct do
      raise "add-tables differs for #{label}:\n  current: #{inspect(current)}\n  direct:  #{inspect(direct)}"
    end

    IO.puts("same add-tables for #{label}: #{inspect(current)}")
  end

  Postgrex.query!(conn, ~s|CREATE SCHEMA "Odd, sch.ema"|, [])

  for ddl <- [
        ~s|CREATE TABLE "Odd, sch.ema"."Mixed Case.t,a\\b" (id int primary key)|,
        ~s|CREATE TABLE public."tab\tle" (id int primary key)|,
        ~s|CREATE TABLE public.before_rename (id int primary key)|,
        ~s|ALTER TABLE public.before_rename RENAME TO after_rename|,
        ~s|CREATE TABLE public.parted (id int primary key) PARTITION BY RANGE (id)|,
        ~s|CREATE TABLE public.parted_1 PARTITION OF public.parted FOR VALUES FROM (0) TO (100)|,
        ~s|CREATE TABLE public.parted_2 PARTITION OF public.parted FOR VALUES FROM (100) TO (200)|,
        ~s|CREATE PUBLICATION eq_tables FOR TABLE "Odd, sch.ema"."Mixed Case.t,a\\b", public."tab\tle", public.after_rename|,
        ~s|CREATE PUBLICATION eq_leaves FOR TABLE public.parted|,
        ~s|CREATE PUBLICATION eq_root FOR TABLE public.parted WITH (publish_via_partition_root = true)|,
        ~s|CREATE PUBLICATION eq_schema FOR TABLES IN SCHEMA "Odd, sch.ema"|,
        ~s|CREATE PUBLICATION eq_empty|
      ] do
    Postgrex.query!(conn, ddl, [])
  end

  for pub <- ~w(eq_tables eq_leaves eq_root eq_schema eq_empty), do: assert_same!.(pub, pub)

  # The measured tables. Only bench_1 receives writes and has a subscriber, as in a project with
  # many published tables where one is busy.
  for i <- 1..max_tables do
    Postgrex.query!(conn, "CREATE TABLE public.bench_#{i} (id serial primary key, details text)", [])
  end

  Postgrex.query!(conn, "GRANT SELECT ON public.bench_1 TO anon", [])
  Postgrex.query!(conn, "ALTER TABLE public.bench_1 ENABLE ROW LEVEL SECURITY", [])

  Postgrex.query!(
    conn,
    """
    CREATE POLICY bench_read ON public.bench_1 TO anon
    USING (details = current_setting('request.jwt.claims', true)::jsonb ->> 'audience')
    """,
    []
  )

  Postgrex.query!(conn, "CREATE PUBLICATION #{publication} FOR TABLE public.bench_1", [])

  Postgrex.query!(
    conn,
    """
    INSERT INTO realtime.subscription (subscription_id, entity, filters, claims)
    VALUES (gen_random_uuid(), 'public.bench_1'::regclass, '{}',
            '{"role":"anon","audience":"allowed","sub":"00000000-0000-0000-0000-000000000000"}'::jsonb)
    """,
    []
  )

  publish = fn tables ->
    list = Enum.map_join(1..tables, ", ", &"public.bench_#{&1}")
    Postgrex.query!(conn, "ALTER PUBLICATION #{publication} SET TABLE #{list}", [])
    assert_same!.("#{tables} bench tables", publication)
  end

  fill = fn
    0 ->
      :ok

    count ->
      Postgrex.query!(
        writer,
        "INSERT INTO public.bench_1 (details) SELECT 'allowed' FROM generate_series(1, $1)",
        [count]
      )
  end

  drain_fully = fn name ->
    Stream.repeatedly(fn ->
      %Postgrex.Result{num_rows: n} =
        Postgrex.query!(
          conn,
          "SELECT 1 FROM pg_logical_slot_get_changes($1::name, null, null, 'format-version', '2')",
          [name]
        )

      n
    end)
    |> Enum.find(&(&1 == 0))
  end

  # A slot per job and scenario, created when the scenario starts. A slot that sits idle while
  # the other job runs builds a backlog, and draining it can take longer than the measurement.
  job = fn function ->
    name = "bench_slot_#{:erlang.phash2(function)}"

    {fn {_tables, changes} ->
       %Postgrex.Result{rows: rows} =
         Postgrex.query!(
           conn,
           "SELECT wal->>'type', subscription_ids, slot_changes_count FROM #{function}($1, $2, $3, $4)",
           [publication, name, 100_000, 1_048_576]
         )

       # One row per visible change, or the single empty marker row when nothing is visible.
       expected = max(changes, 1)
       ^expected = length(rows)
     end,
     before_scenario: fn {tables, _changes} = input ->
       publish.(tables)

       Postgrex.query!(
         conn,
         "SELECT pg_create_logical_replication_slot($1::name, 'wal2json', temporary => true)",
         [name]
       )

       input
     end,
     before_each: fn {_tables, changes} = input ->
       drain_fully.(name)
       fill.(changes)
       input
     end,
     after_scenario: fn _ ->
       Postgrex.query!(conn, "SELECT pg_drop_replication_slot($1::name)", [name])
     end}
  end

  inputs =
    for tables <- [1, 40, max_tables], changes <- [0, 100], into: %{} do
      {"#{String.pad_leading(Integer.to_string(tables), 3)} tables, #{changes} changes", {tables, changes}}
    end

  Benchee.run(
    %{
      "current (quote_wal2json)" => job.("realtime.list_changes_current"),
      "direct (escape names)" => job.("realtime.list_changes_direct")
    },
    inputs: inputs,
    warmup: 2,
    time: bench_time,
    memory_time: 0,
    print: %{configuration: false}
  )

  GenServer.stop(conn)
  GenServer.stop(writer)
after
  admin!.(~s|DROP DATABASE IF EXISTS "#{scratch}" WITH (FORCE)|)
end
