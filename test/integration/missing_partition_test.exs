defmodule Realtime.Integration.MissingPartitionTest do
  # A tenant has no partition for today when it is new or when Connect hasn't run for some days.
  # async: false because Connect runs in its own process and needs the global stub
  use RealtimeWeb.ConnCase, async: false
  use Mimic

  import Generators

  alias Phoenix.Socket.Message
  alias Realtime.Database
  alias Realtime.Integration.WebsocketClient
  alias Realtime.Tenants.Migrations
  alias RealtimeWeb.Socket.V2Serializer

  @moduletag :capture_log

  @policies [
    :authenticated_all_topic_read,
    :authenticated_write_broadcast,
    :authenticated_write_persistence
  ]

  setup :set_mimic_global

  test "the first private join and its persisted broadcast succeed" do
    topic = random_string()
    full_topic = "realtime:#{topic}"
    %{tenant: tenant, db_conn: db_conn} = tenant_without_partitions(topic)
    hold_connect_before_it_creates_all_partitions()

    {socket, _} = get_connection(tenant, V2Serializer, role: "authenticated")
    WebsocketClient.join(socket, full_topic, %{config: %{broadcast: %{ack: true}, private: true}})
    assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^full_topic}, 5_000

    WebsocketClient.send_user_broadcast(socket, full_topic, "TEST", Jason.encode!(%{"msg" => 1}),
      encoding: :json,
      metadata: %{"persist" => %{}}
    )

    assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok", "response" => %{"id" => id}}}, 1_000
    assert stored_message_ids(db_conn, topic) == [id]
  end

  test "the first persisted broadcast over REST is stored", %{conn: conn} do
    topic = random_string()
    %{tenant: tenant, db_conn: db_conn} = tenant_without_partitions(topic)
    hold_connect_before_it_creates_all_partitions()
    {:ok, token} = token_valid(tenant, "authenticated")

    conn =
      conn
      |> Map.put(:host, "#{tenant.external_id}.supabase.com")
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> post(Routes.broadcast_single_path(conn, :broadcast, topic, "TEST") <> "?private=true&persist=true", %{
        "msg" => 1
      })

    assert response(conn, 202)
    assert_eventually [_id] = stored_message_ids(db_conn, topic)
  end

  defp tenant_without_partitions(topic) do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)
    {:ok, db_conn} = Database.connect(tenant, "realtime_test", :stop)
    create_rls_policies(db_conn, @policies, %{topic: topic})

    %{rows: partitions} =
      Postgrex.query!(
        db_conn,
        "SELECT inhrelid::regclass::text FROM pg_inherits WHERE inhparent = 'realtime.messages'::regclass",
        []
      )

    for [partition] <- partitions, do: Postgrex.query!(db_conn, "DROP TABLE #{partition}", [])

    %{tenant: tenant, db_conn: db_conn}
  end

  # Connect runs migrations right before it creates the partitions for the days around today, so
  # these can't be what makes the request succeed.
  # Sleeping forever is fine: only Connect sleeps, after it has handed out the connection, so the
  # test doesn't wait for it. TestTenantDb.checkout_tenant/1 terminates Connect when the test exits.
  defp hold_connect_before_it_creates_all_partitions,
    do: stub(Migrations, :run_migrations, fn _tenant -> Process.sleep(:infinity) end)

  defp stored_message_ids(db_conn, topic) do
    %{rows: rows} = Postgrex.query!(db_conn, "SELECT id::text FROM realtime.messages WHERE topic = $1", [topic])
    List.flatten(rows)
  end
end
