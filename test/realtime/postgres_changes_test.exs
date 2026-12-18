defmodule Realtime.PostgresChangesTest do
  use Realtime.DataCase, async: true
  use Mimic

  import ExUnit.CaptureLog

  alias Realtime.Database
  alias Realtime.PostgresChanges
  alias Realtime.PostgresChanges.FastlaneSender

  defp claims, do: %{"exp" => System.system_time(:second) + 100_000, "iat" => 0, "role" => "anon"}

  defp pg_change_params(params \\ %{"event" => "*", "schema" => "public"}),
    do: [%{id: UUID.uuid1(), params: params, channel_pid: self(), claims: claims()}]

  describe "with the tenant's tree running" do
    setup do
      %{tenant: tenant} = Integrations.checkout_tenant_connect_and_setup_postgres_changes()
      settings = PostgresChangesHelpers.settings(tenant)
      args = %{"id" => tenant.external_id, "region" => settings["region"]}

      assert nil == PostgresChanges.handle_connect(args)

      response =
        case_wait PostgresChanges.handle_connect(args), timeout: 10_000, interval: 100 do
          {:ok, response} -> response
        else
          last -> flunk("Postgres Changes v2 never became ready: #{inspect(last)}")
        end

      %{tenant: tenant, settings: settings, args: args, response: response}
    end

    test "handle_after_connect/4 keeps the subscriptions in the tenant's table", %{
      tenant: tenant,
      settings: settings,
      response: {_manager, _conn, table} = response
    } do
      [%{id: id}] = params = pg_change_params()

      assert {:ok, [_ | _]} = PostgresChanges.handle_after_connect(response, settings, params, tenant.external_id)

      bin_id = UUID.string_to_binary!(id)
      assert [_ | _] = :ets.select(table, [{{{bin_id, :_, :_}, :"$1"}, [], [:"$1"]}])
    end

    test "handle_after_connect/4 rejects malformed params without touching the table", %{
      tenant: tenant,
      settings: settings,
      response: {_manager, _conn, table} = response
    } do
      params = pg_change_params(%{"filter" => "nope"})

      assert {:error, {:malformed_subscription_params, _}} =
               PostgresChanges.handle_after_connect(response, settings, params, tenant.external_id)

      assert :ets.select(table, [{{{:_, :_, :_}, :_}, [], [true]}]) == []
    end

    test "handle_after_connect/4 reports a rate counter it can't read as its own error", %{
      tenant: tenant,
      settings: settings,
      response: response
    } do
      stub(Realtime.RateCounter, :get, fn _args -> raise "unexpected RateCounter failure" end)

      log =
        capture_log(fn ->
          assert {:error, :rate_counter_error} =
                   PostgresChanges.handle_after_connect(response, settings, pg_change_params(), tenant.external_id)
        end)

      assert log =~ "RateCounterError"
    end

    test "handle_after_connect/4 counts database timeouts and stops reaching the database over the limit", %{
      tenant: tenant,
      settings: settings,
      response: response
    } do
      # A limit of one timeout.
      settings = Map.put(settings, "subcriber_pool_size", 1)
      rate = Realtime.Tenants.subscription_errors_per_second_rate(tenant.external_id, 1)
      {:ok, locker} = Database.connect(tenant, "realtime_test_lock", :stop)

      Postgrex.transaction(locker, fn tx ->
        # Validating reads the publication catalog: it waits on the lock until it is cancelled, as
        # the manager's statement_timeout cancels a slow one.
        Postgrex.query!(tx, "lock table pg_catalog.pg_publication in access exclusive mode", [])

        subscribing =
          Task.async(fn ->
            PostgresChanges.handle_after_connect(response, settings, pg_change_params(), tenant.external_id)
          end)

        cancel_waiting_validation(tx)
        assert {:error, :database_timeout} = Task.await(subscribing)
        assert {:ok, %{sum: 1, limit: %{triggered: true}}} = RateCounterHelper.tick!(rate)

        # Over the limit nothing waits on the lock: the manager's statement_timeout is 5s.
        {us, result} =
          :timer.tc(fn ->
            PostgresChanges.handle_after_connect(response, settings, pg_change_params(), tenant.external_id)
          end)

        assert {:error, :database_timeout} = result
        assert us < 2_000_000
      end)
    end
  end

  test "handle_stop/2 without a tree for the tenant does nothing" do
    assert :ok = PostgresChanges.handle_stop("tenant_#{System.unique_integer([:positive])}", 1_000)
  end

  test "handle_subscribe/3 subscribes the channel to its subscription ids" do
    me = self()
    tenant_id = "tenant_#{System.unique_integer([:positive])}"
    bin_id = :crypto.strong_rand_bytes(16)
    metadata = {:subscriber_fastlane, me, Phoenix.Socket.V1.JSONSerializer, [{bin_id, "id"}], "topic", true}

    assert :ok = PostgresChanges.handle_subscribe([], tenant_id, metadata: metadata)

    assert [{^me, _}] = Registry.lookup(Realtime.PubSub, FastlaneSender.topic(tenant_id, bin_id))
  end

  defp cancel_waiting_validation(conn) do
    sql = """
    select pg_cancel_backend(pid) from pg_stat_activity
    where datname = current_database() and wait_event_type = 'Lock' and query like '%pg_publication_tables%'
    """

    assert_eventually match?(%{rows: [[true]]}, Postgrex.query!(conn, sql, []))
  end
end
