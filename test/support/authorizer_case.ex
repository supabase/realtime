defmodule Realtime.PostgresChanges.AuthorizerCase do
  @moduledoc """
  Setup and helpers for the Postgres Changes v2 tests that read a slot themselves: a tenant
  database with `public.test` in the publication, a pgoutput slot, an in-memory subscriptions
  table and a separate pool for the RLS checks in `:rls_pool`, as the tenant's `Connect` pool.

  Tests tagged `slot: false` get no slot, and tests tagged `pure: true` get no tenant database.
  """

  use ExUnit.CaseTemplate

  alias Realtime.PostgresChanges.Authorizer
  alias Realtime.PostgresChanges.Authorizer.Checks
  alias Realtime.PostgresChanges.Authorizer.Delivery
  alias Realtime.PostgresChanges.Authorizer.Relations
  alias Realtime.PostgresChanges.Authorizer.Rows
  alias Realtime.PostgresChanges.Pgoutput
  alias Realtime.PostgresChanges.Replications
  alias Realtime.PostgresChanges.Subscriptions
  alias Realtime.Database

  using opts do
    quote do
      use Realtime.DataCase, unquote(opts)

      import Realtime.PostgresChanges.AuthorizerCase
      import PostgresChangesHelpers, only: [policy: 1, policy: 2, attach_telemetry: 2, attach_undelivered: 1]

      setup ctx do
        if ctx[:pure], do: :ok, else: setup_tenant(ctx)
      end
    end
  end

  def setup_tenant(ctx) do
    %{tenant: tenant, conn: conn} = tenant_conn()
    table = Subscriptions.new_table()
    slot_name = "test_slot_#{System.unique_integer([:positive])}"
    if ctx[:slot] != false, do: create_slot(conn, slot_name)
    Process.put(:rls_pool, rls_pool(tenant, 2))

    %{conn: conn, table: table, slot_name: slot_name, tenant: tenant}
  end

  @doc "A pool of `size` connections to the tenant database for RLS checks, `size` calls at a time."
  def rls_pool(tenant, size) do
    {:ok, settings} = Database.from_tenant(tenant, "realtime_connect", :stop)
    {:ok, pool} = Database.connect_db(settings, pool_size: size)
    Checks.pool(pool, size, tenant.external_id)
  end

  @doc """
  A tenant database with `public.test` in `Integrations.publication/0`, and a connection to it
  named `conn_name`, a single connection as the worker's.
  """
  def tenant_conn(conn_name \\ "realtime_rls") do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, conn} = Database.connect(tenant, conn_name, :stop)
    Integrations.setup_postgres_changes(conn)
    %{tenant: tenant, conn: conn}
  end

  @doc """
  Subscribes with `claims` as a channel would, the test process standing in for the manager and
  the channel. Options: `:publication`.
  """
  def subscribe(conn, table, params, claims \\ %{"role" => "anon"}, opts \\ []) do
    id = UUID.uuid1()
    {:ok, subscription_params} = Subscriptions.parse_subscription_params(params)
    publication = Keyword.get(opts, :publication, Integrations.publication())
    list = [%{claims: claims, id: id, subscription_params: subscription_params}]

    {Subscriptions.create_in_memory(conn, publication, list, table, self(), self()), UUID.string_to_binary!(id)}
  end

  @doc """
  Consumes what is in the slot and passes it to `Replications.authorize/5` with the
  subscriptions in `table` and any option in `opts`. Options: `:publication`.

  Without an `:emit` in `opts`, waits for every emission and returns what went out as one
  `%Postgrex.Result{}`, in the order it went out.
  """
  def list(conn, table, slot_name, opts \\ []) do
    {read, opts} = slot_reader(conn, table, slot_name, opts)
    read(read, opts)
  end

  defp slot_reader(conn, table, slot_name, opts) do
    {publication, opts} = Keyword.pop(opts, :publication, Integrations.publication())

    read = fn opts ->
      messages = take(conn, slot_name, publication)
      subscriptions = Replications.subscriptions(table)
      {:ok, %{catalog: catalog}} = Replications.settle(conn, [], table |> Subscriptions.relids() |> MapSet.to_list())
      changes = Replications.decode(messages, subscriptions)
      Replications.authorize(conn, changes, subscriptions, Keyword.put(opts, :catalog, catalog))
    end

    {read, Keyword.merge([max_record_bytes: 1_048_576, rls_pool: Process.get(:rls_pool)], opts)}
  end

  defp read(read, opts) do
    if Keyword.has_key?(opts, :emit), do: read.(opts), else: collected(read, opts)
  end

  defp collected(read, opts) do
    case emissions(read, opts) do
      {:emissions, emissions} -> {:ok, emissions |> Enum.concat() |> Rows.result()}
      other -> other
    end
  end

  # Reads the slot with an emit that sends the test what goes out, waits for every emission and
  # returns the rows of each, in the order they went out.
  defp emissions(read, opts) do
    test = self()
    ref = make_ref()
    emit = fn %Postgrex.Result{rows: rows}, _nodes -> send(test, {ref, rows}) && length(rows) end

    case read.(Keyword.put(opts, :emit, emit)) do
      {:ok, task} ->
        Delivery.await_emission(task, nil)
        {:emissions, collect_rows(ref, [])}

      other ->
        other
    end
  end

  defp collect_rows(ref, acc) do
    receive do
      {^ref, rows} -> collect_rows(ref, [rows | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc """
  `list/4` as the worker delivers, through `Delivery.deliver/4`: the read returns with the
  emission still running, which is waited for here. Returns the rows of each emission, in the
  order they went out.
  """
  def streamed(conn, table, slot_name, opts \\ []) do
    {read, opts} = slot_reader(conn, table, slot_name, opts)

    case emissions(read, opts) do
      {:emissions, emissions} -> emissions
    end
  end

  @doc "Every row the worker would emit for what is in the slot, in order."
  def rows(conn, table, slot_name, opts \\ []), do: conn |> streamed(table, slot_name, opts) |> Enum.concat()

  def relid(conn, table \\ "public.test") do
    %{rows: [[relid]]} = Postgrex.query!(conn, "select $1::text::regclass::oid::int8", [table])
    relid
  end

  def subscribe_as(conn, table, claims, params \\ %{}) do
    params = Map.merge(%{"schema" => "public", "table" => "test"}, params)
    {{:ok, _}, id} = subscribe(conn, table, params, Map.put_new(claims, "role", "authenticated"))
    id
  end

  def delivered(conn, table, slot_name, opts \\ []), do: conn |> rows(table, slot_name, opts) |> delivered()

  def delivered(rows) do
    Enum.sort(for [_, _, _, _, record, _, _, ids, []] <- rows, id <- ids, do: {Jason.decode!(record)["id"], id})
  end

  # The claims each RLS check of a batch of what is in the slot runs under, without consuming it.
  def checked_claims(conn, table, slot_name) do
    Process.delete({Relations, :groups})
    prepare_plan(conn, table, slot_name)
    {_version, entries} = Process.get({Relations, :groups})
    [{groups, _layout, _emission}] = Map.values(entries)
    groups |> Tuple.to_list() |> Enum.uniq_by(& &1.check) |> Enum.map(&Jason.decode!(&1.claims_json))
  end

  # What is in the slot, decoded without consuming it and prepared as the worker prepares a batch.
  def prepare_plan(conn, table, slot_name, catalog \\ fresh()) do
    subscriptions = Subscriptions.in_memory(table)
    changes = Pgoutput.decode(peek(conn, slot_name), MapSet.new(Map.keys(subscriptions)))
    cache_key = {table, Subscriptions.version(table)}
    {:ok, plan} = Authorizer.prepare(conn, changes, subscriptions, Process.get(:rls_pool), cache_key, catalog)
    plan
  end

  def peek(conn, slot_name, publication \\ Integrations.publication()),
    do: changes(conn, "peek", slot_name, publication)

  defp take(conn, slot_name, publication), do: changes(conn, "get", slot_name, publication)

  defp changes(conn, read, slot_name, publication) do
    %{rows: rows} =
      Postgrex.query!(
        conn,
        "SELECT data FROM pg_logical_slot_#{read}_binary_changes($1, null, null, 'proto_version', '1', 'publication_names', $2)",
        [slot_name, publication]
      )

    Enum.map(rows, &hd/1)
  end

  @doc "Creates a temporary pgoutput slot on `conn`, which the slot lives as long as."
  def create_slot(conn, slot_name) do
    Postgrex.query!(conn, "select pg_create_logical_replication_slot($1, 'pgoutput', true)", [slot_name])
  end

  def assert_slot_alive(conn, slot_name) do
    assert %{rows: [[1]]} =
             Postgrex.query!(conn, "select count(*)::int from pg_replication_slots where slot_name = $1", [slot_name])
  end

  # A catalog fingerprint no earlier call saw, so the relations are read again.
  def fresh, do: Integer.to_string(System.unique_integer())

  def checks(conn, table, slot_name), do: conn |> checked_claims(table, slot_name) |> length()
end
