defmodule Rollcall.TrackerHelloTest do
  use Rollcall.Case, async: false

  import Rollcall.NetworkHelpers
  import Rollcall.PeerHelpers, only: [refs: 1, mark_tuple: 1]

  # A tracker that starts broadcasts a request to the trackers of its scope. The
  # request is the hello. A peer that receives it replies with a snapshot, as it
  # does for any request.
  #
  # The trackers have the timer off. No test sends a tick, so each message in
  # these tests is the hello or the reply to it.
  #
  # The tracker sends the hello after `init/1` returns. `sync/1` waits for it.

  @node_a :a@host
  @node_b :b@host
  @probe :probe@host

  setup do
    {:ok, network: start_network()}
  end

  describe "a tracker that starts" do
    test "broadcasts one request to the trackers of its scope", %{scope: scope, network: network} do
      _probe = join_probe(network, scope, @probe)

      tracker = start_node(scope, network, @node_a, flush_hello: false)

      # The test reads the raw message. `unwrap/2` of the in-memory transport
      # rewrites the origin, and it hides an origin that is not the tracker pid.
      assert_receive {:in_memory, ^scope, @node_a, {:request, ^tracker} = request}, 1_000
      assert Rollcall.Tracker.Messages.message?(request)

      # The tracker sends no second hello and no heartbeat.
      refute_receive {:in_memory, _scope, _node, _message}, 50
    end
  end

  describe "a peer that receives the hello" do
    test "replies with a snapshot, and the new tracker holds the entries before its first tick", %{
      scope: scope,
      network: network
    } do
      a = start_node(scope, network, @node_a)
      ref = track(a, start_client(), "partition", "key")

      b = start_node(scope, network, @node_b)

      # b sent the hello. a replies. b applies the reply.
      sync(b)
      sync(a)
      sync(b)

      assert refs(peer(b, @node_a)) == [ref]
      assert mark_tuple(peer(b, @node_a)) == {tracker_state(a).incarnation, 1}
    end
  end
end
