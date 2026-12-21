defmodule Integration.FullsweepAfterTest do
  # Changes the global fullsweep_after value
  use RealtimeWeb.ConnCase, async: false

  alias Phoenix.Socket.Message
  alias Realtime.Integration.WebsocketClient

  @key {RealtimeWeb.UserSocket, :websocket_fullsweep_after}
  @config %{broadcast: %{self: true}, private: false, presence: %{enabled: false}}
  @fullsweep_after 7

  setup do
    tenant = TestTenantDb.checkout_tenant(run_migrations: true)

    previous = :persistent_term.get(@key)
    :persistent_term.put(@key, @fullsweep_after)
    on_exit(fn -> :persistent_term.put(@key, previous) end)

    %{tenant: tenant}
  end

  test "transport and channel processes use the value read at runtime", %{tenant: tenant} do
    {socket, _} = get_connection(tenant)
    topic = "realtime:#{random_string()}"

    :ok = WebsocketClient.join(socket, topic, %{config: @config})
    assert_receive %Message{topic: ^topic, event: "phx_reply", payload: %{"status" => "ok"}}, 500

    id = RealtimeWeb.UserSocket.subscribers_id(tenant.external_id)
    [%{pid: transport_pid}] = Enum.filter(Phoenix.Debug.list_sockets(), &(&1.id == id))
    {:ok, [%{pid: channel_pid}]} = Phoenix.Debug.list_channels(transport_pid)

    assert Process.info(transport_pid, :fullsweep_after) == {:fullsweep_after, @fullsweep_after}
    assert Process.info(channel_pid, :fullsweep_after) == {:fullsweep_after, @fullsweep_after}
  end
end
