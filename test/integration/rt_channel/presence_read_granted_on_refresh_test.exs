defmodule Realtime.Integration.RtChannel.PresenceReadGrantedOnRefreshTest do
  use RealtimeWeb.ConnCase,
    async: true,
    parameterize: [%{serializer: Phoenix.Socket.V1.JSONSerializer}, %{serializer: RealtimeWeb.Socket.V2Serializer}]

  import Generators

  alias Phoenix.Socket.Message
  alias Realtime.Integration.WebsocketClient

  @moduletag :capture_log

  setup [:checkout_tenant, :rls_context]

  # A client that joins a private channel with presence enabled but without presence.read gets no
  # presence_state. When a new access_token grants presence.read, the channel starts to send it
  # presence_diff, so it must also get the current presence_state. Clients such as realtime-js hold
  # every presence_diff until a presence_state arrives.
  @tag policies: [
         :authenticated_read_broadcast,
         :authenticated_write_broadcast_and_presence,
         :authenticated_read_presence_based_on_claim
       ]
  test "a client granted presence.read on a new access_token receives presence_state",
       %{tenant: tenant, topic: topic, serializer: serializer} do
    realtime_topic = "realtime:#{topic}"
    parent = self()

    # A member that is already present on the topic
    member_inbox = spawn_link(fn -> forward_frames(parent, :member) end)
    {:ok, member_token} = token_valid(tenant, "authenticated", %{presence_read: true})

    {:ok, member} =
      WebsocketClient.connect(member_inbox, uri(tenant, serializer), serializer, [{"x-api-key", member_token}])

    WebsocketClient.join(member, realtime_topic, %{
      config: %{presence: %{key: "member", enabled: true}, private: true}
    })

    assert_receive {:member, %Message{event: "phx_reply", payload: %{"status" => "ok"}}}, 1000
    assert_receive {:member, %Message{event: "presence_state"}}, 1000

    track = %{type: "presence", event: "TRACK", payload: %{status: "online"}}
    WebsocketClient.send_event(member, realtime_topic, "presence", track)
    assert_receive {:member, %Message{event: "presence_diff"}}, 1000

    # The client joins without presence.read
    {socket, _} = get_connection(tenant, serializer, role: "authenticated", claims: %{presence_read: false})

    WebsocketClient.join(socket, realtime_topic, %{
      config: %{presence: %{key: "client", enabled: true}, private: true}
    })

    assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^realtime_topic}, 1000
    refute_receive %Message{event: "presence_state", topic: ^realtime_topic}, 500

    # It signs in with a token that grants presence.read
    {:ok, new_token} =
      generate_token(tenant, %{exp: System.system_time(:second) + 1000, role: "authenticated", presence_read: true})

    WebsocketClient.send_event(socket, realtime_topic, "access_token", %{"access_token" => new_token})
    refute_receive %Message{event: "phx_close", topic: ^realtime_topic}, 500

    # presence_diff now reaches the client
    update = %{type: "presence", event: "TRACK", payload: %{status: "away"}}
    WebsocketClient.send_event(member, realtime_topic, "presence", update)
    assert_receive %Message{event: "presence_diff", topic: ^realtime_topic}, 1000

    # and so does the presence_state that the client needs to apply them
    assert_receive %Message{event: "presence_state", payload: %{"member" => _}, topic: ^realtime_topic}, 1000
  end

  @tag policies: [
         :authenticated_read_broadcast,
         :authenticated_write_broadcast_and_presence,
         :authenticated_read_presence_based_on_claim
       ]
  test "a client that already has presence.read gets no new presence_state on a new access_token",
       %{tenant: tenant, topic: topic, serializer: serializer} do
    realtime_topic = "realtime:#{topic}"

    {socket, _} = get_connection(tenant, serializer, role: "authenticated", claims: %{presence_read: true})

    WebsocketClient.join(socket, realtime_topic, %{
      config: %{presence: %{key: "client", enabled: true}, private: true}
    })

    assert_receive %Message{event: "phx_reply", payload: %{"status" => "ok"}, topic: ^realtime_topic}, 1000
    assert_receive %Message{event: "presence_state", topic: ^realtime_topic}, 1000

    {:ok, new_token} =
      generate_token(tenant, %{exp: System.system_time(:second) + 1000, role: "authenticated", presence_read: true})

    WebsocketClient.send_event(socket, realtime_topic, "access_token", %{"access_token" => new_token})

    refute_receive %Message{event: "phx_close", topic: ^realtime_topic}, 500
    refute_receive %Message{event: "presence_state", topic: ^realtime_topic}, 500
  end

  defp forward_frames(parent, tag) do
    receive do
      frame -> send(parent, {tag, frame})
    end

    forward_frames(parent, tag)
  end
end
