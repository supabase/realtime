---------- MODULE PresenceReplay -------------
EXTENDS Presence, TraceData

(***************************************************************************)
(* This module checks that a trace of the implementation is a behaviour of *)
(* the model in Presence.                                                  *)
(*                                                                         *)
(* The module TraceData comes from Rollcall.TraceExport. It defines Trace, *)
(* a sequence with one record for each event of the run. The module walks  *)
(* the trace from the first record to the last. Each record must match one *)
(* action of Presence, and the state after the action must agree with the *)
(* record. When no action matches the next record, TLC reports a deadlock. *)
(* The last state of the error trace shows the records that matched, in    *)
(* done. The first record that is not in done did not match.               *)
(*                                                                         *)
(* A trace that TLC checks without an error is a behaviour of the model.   *)
(*                                                                         *)
(* The mapping from the records to the actions:                            *)
(*                                                                         *)
(* started          Start                                                  *)
(* track            Track, or Replace when the record has a leave          *)
(* untrack          Untrack, or no step when no entry matched              *)
(* round            Tick, with the records of the heartbeats, the targeted *)
(*                  snapshots and the requests of the period               *)
(* peer_message     Deliver of a snapshot or a diff                        *)
(* reply            Deliver of a request                                   *)
(* dropped          Drop                                                   *)
(* purged           Purge, or no step when the peer held no entry          *)
(* goodbye          Stop                                                   *)
(* kill             Crash                                                  *)
(***************************************************************************)

VARIABLE done

replayVars == <<vars, done>>

Pending == { k \in 1..Len(Trace) : k \notin done }

(***************************************************************************)
(* The index of the next record and the record.                            *)
(***************************************************************************)
Cur == CHOOSE k \in Pending : \A m \in Pending : k <= m

Rec == Trace[Cur]

(***************************************************************************)
(* The model has no hello. A tracker that starts broadcasts a request, and *)
(* the implementation emits no record for the send. The record of the      *)
(* reply is the first record of the hello. ReplyStep adds the request when *)
(* it is not in flight.                                                    *)
(***************************************************************************)

(***************************************************************************)
(* The records of one period. A period starts at a round record. It ends   *)
(* at the next round, start, goodbye or kill record. The Tick of the model *)
(* covers the heartbeats, the targeted snapshots and the requests of the   *)
(* period.                                                                 *)
(*                                                                         *)
(* A track or an untrack can fall inside a period. It happened after the   *)
(* tick of its own tracker and before the tick of another. The model takes *)
(* the Tick first. The track record is the next record after the Tick.     *)
(***************************************************************************)
PeriodEnds == {"round", "started", "goodbye", "kill"}

PeriodEnd ==
  IF \E k \in (Cur + 1)..Len(Trace) : Trace[k].kind \in PeriodEnds
  THEN CHOOSE k \in (Cur + 1)..Len(Trace) :
         /\ Trace[k].kind \in PeriodEnds
         /\ \A m \in (Cur + 1)..(k - 1) : Trace[m].kind \notin PeriodEnds
  ELSE Len(Trace) + 1

IsTickRecord(r) ==
  \/ r.kind \in {"heartbeat_snapshot", "heartbeat_diff", "request_sent"}
  \/ r.kind = "reply" /\ r.trigger = "tick"

PeriodRecords == { k \in (Cur + 1)..(PeriodEnd - 1) : IsTickRecord(Trace[k]) }

HeartbeatRecords(n) ==
  { k \in PeriodRecords :
      /\ Trace[k].node = n
      /\ Trace[k].kind \in {"heartbeat_snapshot", "heartbeat_diff"} }

TargetedRecord(n, d) ==
  \E k \in PeriodRecords :
    /\ Trace[k].kind = "reply"
    /\ Trace[k].node = n
    /\ Trace[k].to = d

RequestRecord(n, d) ==
  \E k \in PeriodRecords :
    /\ Trace[k].kind = "request_sent"
    /\ Trace[k].node = n
    /\ Trace[k].to = d

SnapshotMessage(n, d, r) ==
  [ kind |-> "snapshot",
    src |-> n,
    dest |-> d,
    state |-> r.refs,
    age |-> 0,
    stamp |-> [incarnation |-> r.incarnation, version |-> r.version] ]

DiffMessage(n, d, r) ==
  [ kind |-> "diff",
    src |-> n,
    dest |-> d,
    age |-> 0,
    stamp |-> [incarnation |-> r.incarnation, version |-> r.version],
    from |-> r.from,
    joins |-> r.joins,
    leaves |-> r.leaves ]

(***************************************************************************)
(* The heartbeat of n in the period agrees with the messages that Tick     *)
(* sent. The record fixes the kind. A targeted snapshot is the same        *)
(* message as a broadcast snapshot, so a diff period is also checked for   *)
(* the snapshots that the model sent and the records that the period has.  *)
(***************************************************************************)
HeartbeatAgrees(n) ==
  /\ Cardinality(HeartbeatRecords(n)) = 1
  /\ LET r == Trace[CHOOSE k \in HeartbeatRecords(n) : TRUE]
     IN \A d \in RunningPeers(n) :
          IF r.kind = "heartbeat_snapshot"
          THEN /\ SnapshotMessage(n, d, r) = Heartbeat(n, d, "snapshot")
               /\ Heartbeat(n, d, "snapshot") \in msgs'
               /\ Heartbeat(n, d, "diff") \notin msgs'
               /\ ~TargetedRecord(n, d)
          ELSE /\ DiffMessage(n, d, r) = Heartbeat(n, d, "diff")
               /\ Heartbeat(n, d, "diff") \in msgs'
               /\ (Heartbeat(n, d, "snapshot") \in msgs') = TargetedRecord(n, d)

TargetedAgrees(n) ==
  \A k \in PeriodRecords :
    (Trace[k].kind = "reply" /\ Trace[k].node = n) =>
      /\ Trace[k].to \in RunningPeers(n)
      /\ SnapshotMessage(n, Trace[k].to, Trace[k]) = Heartbeat(n, Trace[k].to, "snapshot")

RequestsAgree(n) ==
  \A d \in RunningPeers(n) : (Request(n, d) \in msgs') = RequestRecord(n, d)

RoundStep ==
  /\ Rec.kind = "round"
  /\ Tick
  /\ \A k \in PeriodRecords : Trace[k].node \in Running
  /\ \A n \in Running : HeartbeatAgrees(n) /\ TargetedAgrees(n) /\ RequestsAgree(n)
  /\ done' = done \cup {Cur} \cup PeriodRecords

(***************************************************************************)
(* The steps with one record.                                              *)
(***************************************************************************)
StartedStep ==
  /\ Rec.kind = "started"
  /\ Start(Rec.node)

TrackStep ==
  /\ Rec.kind = "track"
  /\ Cardinality(Rec.joins) = 1
  /\ Cardinality(Rec.leaves) \in {0, 1}
  /\ \E r \in Rec.joins :
       IF Rec.leaves = {}
       THEN Track(Rec.node, r)
       ELSE \E old \in Rec.leaves : Replace(Rec.node, old, r)
  /\ trackers'[Rec.node].version = Rec.version

UntrackStep ==
  /\ Rec.kind = "untrack"
  /\ Rec.joins = {}
  /\ IF Rec.leaves = {}
     THEN UNCHANGED vars
     ELSE /\ Cardinality(Rec.leaves) = 1
          /\ \E r \in Rec.leaves : Untrack(Rec.node, r)
          /\ trackers'[Rec.node].version = Rec.version

DeliverStep ==
  /\ Rec.kind = "peer_message"
  /\ Rec.message \in {"snapshot", "diff"}
  /\ \E m \in msgs :
       /\ m.src = Rec.from
       /\ m.dest = Rec.node
       /\ m.kind = Rec.message
       /\ m.stamp = [incarnation |-> Rec.incarnation, version |-> Rec.version]
       /\ Deliver(m)
  /\ LET old == trackers[Rec.node].peers[Rec.from]
         new == trackers'[Rec.node].peers[Rec.from]
     IN /\ new.replica \ old.replica = Rec.joins
        /\ old.replica \ new.replica = Rec.leaves
        /\ new.behind = Rec.behind

(***************************************************************************)
(* The reply is the receive of a request. The tracker that held no record  *)
(* of the requester emits no peer_message record. A tracker that held one  *)
(* emits it after the reply. PeerRequestStep takes that record.            *)
(***************************************************************************)
ReplyStep ==
  /\ Rec.kind = "reply"
  /\ Rec.trigger = "request"
  /\ LET requester == Rec.to
         replier == Rec.node
     IN /\ IF Request(requester, replier) \in msgs
           THEN Deliver(Request(requester, replier))
           ELSE /\ trackers[replier].running
                /\ trackers[requester].running
                /\ trackers' = [trackers EXCEPT
                     ![replier].peers[requester] =
                       [trackers[replier].peers[requester] EXCEPT !.silent_beats = 0],
                     ![replier].replied =
                       IF TargetedSnapshots
                       THEN [@ EXCEPT ![requester] = trackers[replier].version]
                       ELSE @]
                /\ msgs' = msgs \cup {Heartbeat(replier, requester, "snapshot")}
                /\ UNCHANGED <<used, drops, clients, lossless>>
        /\ SnapshotMessage(replier, requester, Rec) \in msgs'

PeerRequestStep ==
  /\ Rec.kind = "peer_message"
  /\ Rec.message = "request"
  /\ UNCHANGED vars

DropStep ==
  /\ Rec.kind = "dropped"
  /\ IF /\ Rec.message = "request"
        /\ \A m \in msgs : ~(m.kind = "request" /\ m.src = Rec.from /\ m.dest = Rec.to)
     THEN UNCHANGED vars
     ELSE \E m \in msgs :
            /\ m.src = Rec.from
            /\ m.dest = Rec.to
            /\ m.kind = Rec.message
            /\ \/ m.kind = "request"
               \/ m.stamp = [incarnation |-> Rec.incarnation, version |-> Rec.version]
            /\ Drop(m)

PurgedStep ==
  /\ Rec.kind = "purged"
  /\ IF Rec.leaves = {}
     THEN UNCHANGED vars
     ELSE /\ Replica(Rec.node, Rec.from) = Rec.leaves
          /\ Purge(Rec.node, Rec.from)

KillStep ==
  /\ Rec.kind = "kill"
  /\ Crash(Rec.node)

GoodbyeStep ==
  /\ Rec.kind = "goodbye"
  /\ Stop(Rec.node)
  /\ \A d \in RunningPeers(Rec.node) :
       SnapshotMessage(Rec.node, d, [refs |-> {}, incarnation |-> Rec.incarnation, version |-> Rec.version])
         \in msgs'

OneRecordStep ==
  /\ \/ StartedStep
     \/ TrackStep
     \/ UntrackStep
     \/ DeliverStep
     \/ ReplyStep
     \/ PeerRequestStep
     \/ DropStep
     \/ PurgedStep
     \/ KillStep
     \/ GoodbyeStep
  /\ done' = done \cup {Cur}

ReplayInit == Init /\ done = {}

ReplayNext ==
  \/ /\ Pending # {}
     /\ \/ RoundStep
        \/ OneRecordStep
  \/ /\ Pending = {}
     /\ UNCHANGED replayVars

ReplaySpec == ReplayInit /\ [][ReplayNext]_replayVars

====================================================================================
