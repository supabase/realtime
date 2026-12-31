defmodule Realtime.PostgresChanges.SubscriptionManager do
  @moduledoc """
  Monitors a tenant's Postgres Changes v2 subscribers and removes their subscriptions when they
  exit. Stops the tenant's tree when idle, in the wrong region, or no longer on the v2 driver.
  """
  use GenServer
  use Realtime.Logs

  alias Realtime.Database
  alias Realtime.Helpers
  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.Subscriptions
  alias Realtime.Telemetry
  alias Realtime.Tenants.Connect
  alias Realtime.Tenants.Rebalancer

  @noconnection_grace_ms 15_000
  @check_oids_interval 60_000
  @check_no_users_interval 60_000
  @stop_after 60_000 * 10
  @subs_pool_statement_timeout :timer.seconds(5)
  @subs_pool_queue_target :timer.seconds(2)
  @connect_topic_prefix Connect.syn_topic_prefix()

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{"id" => id} = args) do
    Process.set_label({__MODULE__, id})
    Logger.metadata(external_id: id, project: id)
    {:ok, nil, {:continue, {:connect, args}}}
  end

  @impl true
  def handle_continue({:connect, %{"id" => id} = args}, nil) do
    %Realtime.Api.Tenant{} = tenant = Realtime.Tenants.Cache.get_tenant_by_external_id(id)
    extension = Realtime.PostgresCdc.filter_settings("postgres_cdc_rls", tenant.extensions)
    extension = Map.put(extension, "subs_pool_size", Map.get(extension, "subcriber_pool_size", 4))
    publication = extension["publication"]

    with {:ok, settings} <- Database.from_settings(extension, "realtime_subscription_manager_pub"),
         {:ok, conn} <-
           Database.connect_db(settings,
             after_connect: {Postgrex, :query!, ["SET statement_timeout = #{@subs_pool_statement_timeout}", []]},
             queue_target: @subs_pool_queue_target
           ),
         {:ok, oids} <- Subscriptions.fetch_publication_tables(conn, publication) do
      monitor_subscribers(args["subscribers_pids_table"])

      # Best effort: carry on if migrations haven't finished
      Connect.await_migrations(tenant)

      PostgresChanges.update_meta(id, %{
        manager: self(),
        subs_pool: conn,
        subscriptions_table: args["subscriptions_table"]
      })

      check_region_interval = Map.get(args, :check_region_interval, rebalance_check_interval_in_ms())
      send_region_check_message(check_region_interval)

      state = %{
        id: id,
        tenant_metadata: Telemetry.tenant_metadata(tenant),
        conn: conn,
        publication: publication,
        subscriptions_table: args["subscriptions_table"],
        subscribers_pids_table: args["subscribers_pids_table"],
        oids: oids,
        check_oids_ref: schedule(:check_oids, @check_oids_interval),
        no_users_ref: schedule(:check_no_users, @check_no_users_interval),
        no_users_ts: nil,
        check_region_interval: check_region_interval
      }

      {:noreply, state}
    else
      {:error, reason} ->
        log_error("SubscriptionManagerConnectionFailed", reason)
        {:stop, {:shutdown, reason}, nil}
    end
  end

  @impl true
  def handle_info({:subscribed, {pid, id}}, state) do
    bin_id = UUID.string_to_binary!(id)

    if :ets.match(state.subscribers_pids_table, {pid, bin_id, :_, :_}) == [],
      do: :ets.insert(state.subscribers_pids_table, {pid, bin_id, Process.monitor(pid), node(pid)})

    {:noreply, %{state | no_users_ts: nil}}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    bin_ids = for {_pid, bin_id, _ref, _node} <- :ets.take(state.subscribers_pids_table, pid), do: bin_id

    cond do
      bin_ids == [] -> :ok
      reason == :noconnection -> Process.send_after(self(), {:forget, bin_ids}, @noconnection_grace_ms)
      true -> Subscriptions.delete_in_memory(state.subscriptions_table, bin_ids)
    end

    {:noreply, state}
  end

  # A subscriber whose node reconnects resubscribes with the same ids, which monitors it again.
  def handle_info({:forget, bin_ids}, state) do
    resubscribed = MapSet.new(:ets.select(state.subscribers_pids_table, [{{:_, :"$1", :_, :_}, [], [:"$1"]}]))

    case Enum.reject(bin_ids, &MapSet.member?(resubscribed, &1)) do
      [] -> :ok
      gone -> Subscriptions.delete_in_memory(state.subscriptions_table, gone)
    end

    {:noreply, state}
  end

  def handle_info(:check_oids, %{conn: conn, publication: publication, oids: old_oids} = state) do
    Helpers.cancel_timer(state.check_oids_ref)

    oids =
      case Subscriptions.fetch_publication_tables(conn, publication) do
        {:ok, ^old_oids} ->
          old_oids

        {:ok, new_oids} ->
          Logger.warning("Found new oids #{inspect(new_oids, pretty: true)}")
          resubscribe_all(state)
          new_oids

        {:error, reason} ->
          log_error("CheckOidsError", reason)
          old_oids
      end

    {:noreply, %{state | oids: oids, check_oids_ref: schedule(:check_oids, @check_oids_interval)}}
  end

  def handle_info(:check_no_users, %{subscribers_pids_table: tid, no_users_ts: ts} = state) do
    Helpers.cancel_timer(state.no_users_ref)
    subscribers = :ets.info(tid, :size)

    Telemetry.execute([:realtime, :postgres_changes, :subscribers], %{count: subscribers}, state.tenant_metadata)

    no_users_ts =
      cond do
        not v2_driver?(state.id) ->
          Logger.info("Stopping Postgres Changes v2 for tenant: the tenant no longer uses it, channels subscribe again")
          PostgresChanges.handle_stop(state.id, 15_000, PostgresChanges.driver_changed_reason())
          ts

        subscribers > 0 ->
          nil

        ts != nil and ts + @stop_after < now() ->
          Logger.info("Stopping Postgres Changes v2 for tenant due to no active subscriptions")
          PostgresChanges.handle_stop(state.id, 15_000)
          ts

        true ->
          ts || now()
      end

    {:noreply, %{state | no_users_ts: no_users_ts, no_users_ref: schedule(:check_no_users, @check_no_users_interval)}}
  end

  def handle_info({:check_region, previous_nodes_set}, state) do
    case Rebalancer.check(previous_nodes_set, MapSet.new(Node.list()), state.id) do
      :ok ->
        :ok

      :retry ->
        send_region_check_message(state.check_region_interval)

      {:error, :wrong_region} ->
        Logger.warning("Rebalancing Postgres Changes v2 for a closer region")
        PostgresChanges.handle_stop(state.id, 15_000)
    end

    {:noreply, state}
  end

  # connect:<tenant> broadcasts still in the mailbox after Connect.await_migrations/2 unsubscribes
  def handle_info(%Phoenix.Socket.Broadcast{topic: @connect_topic_prefix <> _}, state), do: {:noreply, state}

  def handle_info(msg, state) do
    log_error("UnhandledProcessMessage", msg)
    {:noreply, state}
  end

  # The tables outlive a restart of this process, but its monitors don't.
  defp monitor_subscribers(subscribers_pids_table) do
    subscribers_pids_table
    |> :ets.tab2list()
    |> Enum.each(fn {pid, bin_id, _old_ref, node} = row ->
      :ets.delete_object(subscribers_pids_table, row)
      :ets.insert(subscribers_pids_table, {pid, bin_id, Process.monitor(pid), node})
    end)
  end

  defp resubscribe_all(state) do
    Subscriptions.clear(state.subscriptions_table)
    rows = :ets.tab2list(state.subscribers_pids_table)
    Enum.each(rows, fn {_pid, _bin_id, ref, _node} -> Process.demonitor(ref, [:flush]) end)

    rows
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.each(&send(&1, :postgres_subscribe))

    :ets.delete_all_objects(state.subscribers_pids_table)
  end

  defp schedule(message, ms), do: Process.send_after(self(), message, ms)

  # A tenant missing from the cache keeps the tree; only a driver other than this one stops it.
  defp v2_driver?(id) do
    case Realtime.Tenants.Cache.get_tenant_by_external_id(id) do
      %Realtime.Api.Tenant{} = tenant -> Realtime.PostgresCdc.driver(tenant) == {:ok, PostgresChanges}
      nil -> true
    end
  end

  defp send_region_check_message(check_region_interval),
    do: Process.send_after(self(), {:check_region, MapSet.new(Node.list())}, check_region_interval)

  defp now, do: System.system_time(:millisecond)

  defp rebalance_check_interval_in_ms, do: Application.fetch_env!(:realtime, :rebalance_check_interval_in_ms)
end
