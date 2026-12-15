defmodule Rollcall.Metrics do
  @moduledoc """
  The telemetry events of Rollcall.

  The functions of this module return the names of the events. Use them to
  attach a handler. Do not write the names again in another module.

  Each event has the key `scope` in its metadata. It is the scope of the tracker
  that emits the event. The events carry no other identity. In Realtime, the
  scope is the tenant, so the application chooses what to do with it.

  ## Events

    * `tracker_start/0` - a tracker started. The tracker emits the event at
      the end of `init/1`.

      Measurements: none. Metadata: `scope`.

    * `tracker_stop/0` - a tracker stops. The tracker emits the event from
      `terminate/2`.

      Measurements: none. Metadata: `scope` and `reason`. The `reason` is the
      reason that `terminate/2` receives. It is `:normal` when the grace period
      ends. It is `:shutdown` or `{:shutdown, term}` when a supervisor stops the
      tracker. Any other value is a crash. A tracker that receives the exit
      signal `:kill` runs no callback, so it emits no event.

    * `tracker_peer_purge/0` - a tick deleted a peer record, because the peer was
      silent for the silence threshold.

      Measurement: `entries`, the number of entries that left with the record.
      Metadata: `scope`, `node` and `stale`. `node` is the node of the peer.
      `stale` is `true` when `entries` is more than 0.

      A peer that stops sends a goodbye, and the goodbye removes its entries. The
      tracker keeps the empty record until the threshold, so a purge with
      `stale: false` is normal. A purge with `stale: true` means that no goodbye
      arrived, and the threshold removed the entries.

    * `tracker_peers/0` - the state of the peers after a tick. The tracker emits
      the event at the end of each tick, after it purged the silent peers.

      Measurements:

        * `count` - the number of peer records.
        * `overdue_count` - the number of peers that hold entries and have
          `silent_ticks` above 1. See `Rollcall.Tracker.Peer.overdue?/1`.
        * `max_silent_ticks` - the highest `silent_ticks` of the peers that hold
          entries. It is 0 when no peer holds entries.

      Metadata: `scope`.

      A tick counts one quiet period for each peer, and a message from the peer
      resets the count. A peer that sends one heartbeat in each period has
      `silent_ticks` 1 at each tick. A value above 1 is a missed heartbeat. The
      tracker purges the peer when the value reaches the silence threshold.
      A peer that holds no entries has nothing to lose, so the event does not
      count it in `overdue_count` or `max_silent_ticks`.

    * `tracker_heartbeat_send/0` - a tick sent a heartbeat. The event measures
      the time that the tracker spends to build the message and to call
      `Rollcall.Transport.broadcast/2`.

      Measurements: `duration` and `entries`. The `duration` is in native time
      units. `entries` is the number of entries in the message. For a diff, it
      is the number of joins plus the number of leaves.

      Metadata: `scope` and `kind`. The `kind` is the kind of the message:
      `:snapshot` or `:diff`.

    * `tracker_heartbeat_apply/0` - the tracker applied a message from a peer.
      The event measures the time that the tracker spends to change the peer
      record, the replica and the view. It does not include the publish. See
      `tracker_publish/0`.

      Measurement: `duration`, in native time units.

      Metadata: `scope`, `node` and `kind`. `node` is the node of the peer. The
      `kind` is the kind of the message: `:snapshot`, `:diff` or `:request`.

      The tracker emits no event for a message that it drops, or for a request
      from a node that has no peer record.

    * `tracker_changes/0` - the publisher of the tracker got changes from the
      tracker. The publisher emits one event for each set of changes that the
      tracker commits.

      Measurement: `entries`, the number of joins plus the number of leaves in
      the changes.

      Metadata: `scope` and `source`. The `source` is the cause of the changes:
      `:local` for a track, an untrack or a process that exited, `:peer` for a
      message from a peer, and `:purge` for the purge of a peer.

      The publisher holds changes and merges them before it publishes them, so
      one diff can hold changes from more than one source. This event counts the
      changes by source before the merge.

    * `tracker_publish/0` - the publisher of the tracker published the changes
      of one partition. The publisher emits one event for each call to
      `Rollcall.Transport.publish/3`. The event measures the time of that call.
      The time depends on the subscribers that the transport serves, so it is
      apart from the time to apply a message.

      Measurements:

        * `duration` - the time of the call, in native time units.
        * `entries` - the number of joins plus the number of leaves in the diff
          of the partition.
        * `longest_wait` - the time from when the tracker sent the oldest change
          in the diff to the start of the call, in native time units. It
          includes the time in the mailbox of the publisher and the time that
          the publisher held the change.

      Metadata: `scope`.

      The publisher emits no event when there are no changes to publish.

    * `tracker_request_send/0` - a tick sent a request for a snapshot to a peer
      that is behind. The tracker emits one event for each request.

      Measurements: none. Metadata: `scope` and `node`. `node` is the node of the
      peer.

      A tracker sends a request in each tick until a snapshot of the peer clears
      the `behind` flag. The number of events for one peer shows how long the
      peer stays behind.

    * `tracker_reply_send/0` - the tracker sent a snapshot to one peer. The
      snapshot is the reply to a request, or a targeted snapshot that a tick
      sends. The event measures the time that the tracker spends to build the
      snapshot and to call `Rollcall.Transport.send_to/3`.

      Measurements: `duration` and `entries`. The `duration` is in native time
      units. `entries` is the number of entries in the snapshot.

      Metadata: `scope`, `node` and `trigger`. `node` is the node of the peer.
      `trigger` is `:request` for the reply to a request and `:tick` for a
      targeted snapshot that a tick sends.

      The tracker replies to a request from a node that has no peer record. The
      event does not tell the two cases apart.

    * `tracker_usage/0` - the resources that a tracker uses. The tracker emits
      the event at the end of each tick, after it purged the silent peers.

      Measurements:

        * `entries` - the number of entries in the view: the local entries plus
          the entries of the peers.
        * `process_bytes` - the memory of the tracker process, in bytes. It is the
          `:memory` value of `Process.info/2`.
        * `ets_bytes` - the memory of the view table, in bytes.
        * `publisher_bytes` - the memory of the publisher process of the
          tracker, in bytes. It is the `:memory` value of `Process.info/2`, so
          it includes the changes that wait in the mailbox. It grows when the
          publisher is behind the tracker.
        * `reductions` - the reductions that the tracker process used since the
          previous tick. For the first tick, it is the reductions since the
          tracker started.

      Metadata: `scope`.
  """

  @typedoc "The name of a telemetry event."
  @type event_name :: [atom(), ...]

  @tracker_peer_purge [:rollcall, :tracker, :peer, :purge]

  @tracker_start [:rollcall, :tracker, :start]

  @tracker_stop [:rollcall, :tracker, :stop]

  @tracker_peers [:rollcall, :tracker, :peers]

  @tracker_heartbeat_send [:rollcall, :tracker, :heartbeat, :send]

  @tracker_heartbeat_apply [:rollcall, :tracker, :heartbeat, :apply]

  @tracker_changes [:rollcall, :tracker, :changes]

  @tracker_publish [:rollcall, :tracker, :publish]

  @tracker_request_send [:rollcall, :tracker, :request, :send]

  @tracker_reply_send [:rollcall, :tracker, :reply, :send]

  @tracker_usage [:rollcall, :tracker, :usage]

  @doc "Returns the name of the event for a purge of a peer record. See the module doc."
  @spec tracker_peer_purge() :: event_name()
  def tracker_peer_purge, do: @tracker_peer_purge

  @doc "Returns the name of the event for the start of a tracker. See the module doc."
  @spec tracker_start() :: event_name()
  def tracker_start, do: @tracker_start

  @doc "Returns the name of the event for the stop of a tracker. See the module doc."
  @spec tracker_stop() :: event_name()
  def tracker_stop, do: @tracker_stop

  @doc "Returns the name of the event for the state of the peers after a tick. See the module doc."
  @spec tracker_peers() :: event_name()
  def tracker_peers, do: @tracker_peers

  @doc "Returns the name of the event for the time to send a heartbeat. See the module doc."
  @spec tracker_heartbeat_send() :: event_name()
  def tracker_heartbeat_send, do: @tracker_heartbeat_send

  @doc "Returns the name of the event for the time to apply a message from a peer. See the module doc."
  @spec tracker_heartbeat_apply() :: event_name()
  def tracker_heartbeat_apply, do: @tracker_heartbeat_apply

  @doc "Returns the name of the event for the changes that the publisher gets. See the module doc."
  @spec tracker_changes() :: event_name()
  def tracker_changes, do: @tracker_changes

  @doc "Returns the name of the event for the time to publish changes. See the module doc."
  @spec tracker_publish() :: event_name()
  def tracker_publish, do: @tracker_publish

  @doc "Returns the name of the event for a request for a snapshot. See the module doc."
  @spec tracker_request_send() :: event_name()
  def tracker_request_send, do: @tracker_request_send

  @doc "Returns the name of the event for a reply to a request. See the module doc."
  @spec tracker_reply_send() :: event_name()
  def tracker_reply_send, do: @tracker_reply_send

  @doc "Returns the name of the event for the resources that a tracker uses. See the module doc."
  @spec tracker_usage() :: event_name()
  def tracker_usage, do: @tracker_usage
end
