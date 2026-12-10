---------- MODULE PresenceReplay -------------
EXTENDS Presence, TraceData

(***************************************************************************)
(* This module checks that a trace of the implementation is a behaviour of *)
(* the model in Presence.                                                  *)
(*                                                                         *)
(* The module TraceData comes from Rollcall.TraceExport. It defines Trace, *)
(* a sequence with one record for each action of the model, in the order   *)
(* of the model. Step i takes the action of record i. When the model       *)
(* cannot take the action, TLC reports a deadlock. The last state of the   *)
(* error trace shows i, the index of the record that failed.               *)
(*                                                                         *)
(* A record with the field sent lists the messages that the implementation *)
(* sent in that action. A message has the shape of a message of Presence.  *)
(* A broadcast has the destination "all".                                  *)
(***************************************************************************)

VARIABLE i

replayVars == <<vars, i>>

(***************************************************************************)
(* The messages of a record. A broadcast is one message for each running   *)
(* peer of the sender.                                                     *)
(***************************************************************************)
Sent(r) ==
  UNION { IF m.dest = "all"
          THEN { [m EXCEPT !.dest = d] : d \in RunningPeers(m.src) }
          ELSE {m} : m \in r.sent }

(***************************************************************************)
(* No message to one peer repeats a broadcast of the record. Sent(r) is a  *)
(* set, so it cannot show the repeat.                                      *)
(***************************************************************************)
NoRepeat(r) == \A m \in r.sent : m.dest = "all" \/ [m EXCEPT !.dest = "all"] \notin r.sent

(***************************************************************************)
(* The messages in flight that a deliver or a drop record can stand for.   *)
(***************************************************************************)
InFlight(r) ==
  { m \in msgs :
      /\ m.src = r.from
      /\ m.dest = r.node
      /\ m.kind = r.message
      /\ \/ m.kind = "request"
         \/ m.stamp = [incarnation |-> r.incarnation, version |-> r.version] }

(***************************************************************************)
(* The model has no hello. A tracker that starts broadcasts a request.     *)
(* This step is the only step that is not an action of Presence.           *)
(***************************************************************************)
Hello(n) ==
  /\ msgs' = msgs \cup { Request(n, d) : d \in RunningPeers(n) }
  /\ UNCHANGED <<trackers, used, drops, clients, lossless>>

(***************************************************************************)
(* The receiver reports the refs that the message added and removed, and   *)
(* its behind flag. They must agree with the receiver of the model.        *)
(***************************************************************************)
Delivered(r) ==
  /\ \E m \in InFlight(r) : Deliver(m)
  /\ LET old == trackers[r.node].peers[r.from]
         new == trackers'[r.node].peers[r.from]
     IN /\ new.replica \ old.replica = r.joins
        /\ old.replica \ new.replica = r.leaves
        /\ new.behind = r.behind

Step(r) ==
  \/ r.kind = "start"   /\ Start(r.node)
  \/ r.kind = "hello"   /\ Hello(r.node)
  \/ r.kind = "track"   /\ Track(r.node, r.ref) /\ trackers'[r.node].version = r.version
  \/ r.kind = "replace" /\ Replace(r.node, r.old, r.ref) /\ trackers'[r.node].version = r.version
  \/ r.kind = "untrack" /\ Untrack(r.node, r.ref) /\ trackers'[r.node].version = r.version
  \/ r.kind = "tick"    /\ Tick /\ msgs' = Sent(r) /\ NoRepeat(r)
  \/ r.kind = "request" /\ Deliver(Request(r.from, r.node)) /\ Sent(r) \subseteq msgs'
  \/ r.kind = "deliver" /\ Delivered(r)
  \/ r.kind = "drop"    /\ \E m \in InFlight(r) : Drop(m)
  \/ r.kind = "purge"   /\ Purge(r.node, r.from) /\ Replica(r.node, r.from) = r.leaves
  \/ r.kind = "stop"    /\ Stop(r.node) /\ Sent(r) \subseteq msgs'
  \/ r.kind = "kill"    /\ Crash(r.node)

ReplayInit == Init /\ i = 1

ReplayNext ==
  \/ i <= Len(Trace) /\ Step(Trace[i]) /\ i' = i + 1
  \/ i > Len(Trace) /\ UNCHANGED replayVars

ReplaySpec == ReplayInit /\ [][ReplayNext]_replayVars

====================================================================================
