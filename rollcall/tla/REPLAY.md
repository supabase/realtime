# Replay of implementation traces against the model

The replay checks that a run of the implementation is a behaviour of the
model. The model proves properties of the protocol. The replay shows that the
code follows the model.

## Run the replay

```
mise run replay
```

The task has two steps.

1. `mix test test/rollcall/replay_test.exs --only replay` runs each scenario.
   A scenario starts trackers on the in-memory network and drives them. The
   test writes the trace to `tla/traces/<scenario>/TraceData.tla`.
2. TLC checks each trace with `PresenceReplay.tla` and
   `PresenceReplay.cfg`.

TLC reports "No error has been found" when the trace is a behaviour of the
model. TLC reports a deadlock when a record does not match. The last state
of the error trace shows `i`, the index of the record that failed. Count the
records from 1 in `TraceData.tla`.

Git ignores `tla/traces/`.

CI runs the same two steps in the workflow `Rollcall Tests`. Step 1 is the
`mix test` command. Step 2 is `tla/check_traces.sh`, which runs TLC on each
trace. The script fails when it finds no trace.

## How a trace becomes a behaviour

`Rollcall.TraceExport` (in `test/support`) converts the trace points of a run
to the module `TraceData`. It renames the nodes to `n1`, `n2`, the refs to
`r1`, `r2`, and the incarnations to the number of starts of the node.

The exporter writes one record for each action of the model, in the order of
the model. A `tick` record holds the heartbeats, targeted snapshots and
requests that the trackers sent in one period. `PresenceReplay.tla` extends
`Presence`. Step `i` takes the action of record `i`. The sent messages must
equal the messages of the action.

The model has one `Tick` for the whole cluster. The implementation has one
timer for each tracker. `Rollcall.NetworkHelpers.tick_round/1` makes the
two equal. It queues a `:tick` in every tracker before any tracker runs. Each
tracker then handles its tick before any message of another tracker in that
period. The helper emits the trace point `:rollcall_test_round` at the start
of the period. `tick_round_with/3` also runs one call, such as a track, after
the tick of one tracker and before the replies of the period.

A tracker emits the trace point of a goodbye or of a reply before it sends the
message. The trace point of the receive then follows the trace point of the
send. The other sends happen in a tick, and the exporter puts them in the
`tick` record, so their position in the trace does not matter.

## The scenarios

| Scenario | What it covers |
|---|---|
| `s1_track_and_untrack` | Snapshot and diff heartbeats. Track and untrack. |
| `s2_lost_diff_request_and_targeted_snapshot` | A lost diff, the behind flag, a request, a reply, and the targeted snapshot. |
| `s3_stop_and_restart` | The goodbye. A new incarnation on the same node. |
| `s4_kill_and_purge` | A tracker that dies. The purge after the silence threshold. |
| `s5_replace_entry` | A track call that replaces an entry. An untrack call that matches no entry. |

## What the replay does not cover

- The client of the tracker: subscribe, sync and the diffs to a client.
- Messages that arrive in a later period (`MaxDelay` above 0).
- The exit of a client process (`pid_down`). The event has no refs. The
  exporter raises an error for it.
- The hello of a starting tracker. The tracker emits no trace point for it.
  The model has no hello. The first reply to a node that started is the
  record of the hello. The replay adds the request when the model has none in
  flight.
- Real timers and a real cluster. The scenarios use the manual tick.

## Changes to the model that the replay needed

`Presence.tla` is the step 9 model with two changes. `git log` for the file
shows them.

- **Replace.** A track call for a key that the tracker holds removes the old
  ref and adds the new ref. The tracker counts it as one change and raises
  the version by one. Step 9 had no such action. Two actions would have
  raised the version by two.
- **The goodbye version.** The tracker sends the goodbye at the version of
  the tracker plus one. A peer that holds the current version then applies
  the goodbye. In step 9 the goodbye had the current version. A peer with
  that version ignored it and waited for the purge.
