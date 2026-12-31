# Postgres Changes v2

How Postgres Changes v2 streams, authorizes and delivers changes, and where each piece lives.

## Table of contents

- [Overview](#overview)
- [Process tree](#process-tree)
- [Lifecycle of a change](#lifecycle-of-a-change)
- [Streaming and back-pressure](#streaming-and-back-pressure)
- [Subscribing](#subscribing)
- [The authorizer](#the-authorizer)
- [SQL functions](#sql-functions)
- [Failure handling](#failure-handling)
- [Configuration](#configuration)
- [Observability](#observability)
- [Code map](#code-map)

## Overview

Postgres Changes v1 (`Extensions.PostgresCdcRls`, see [ARCHITECTURE.md](ARCHITECTURE.md#postgres-changes)) stores subscriptions in `realtime.subscription` and calls `realtime.list_changes` on a timer. That one SQL call drains a wal2json slot, applies filters and checks RLS for every change and every subscriber inside the tenant database.

Postgres Changes v2 (`Realtime.PostgresChanges`) is a separate CDC driver that moves that work into Realtime, as the table below sets out. Nothing is written to `realtime.subscription`. A replication connection streams a temporary pgoutput slot and hands committed changes to subscribed tables to a worker in batches, with no polling. Subscribers who share a relation, role, filters and the claims their policies read form one group, and each group gets one RLS check per batch.

`Realtime.PostgresCdc.driver/1` returns `Realtime.PostgresChanges` for a tenant whose `postgres_cdc_default` is `postgres_cdc_rls` and whose `postgres_changes_pgoutput` flag is on. v2 reads the same `postgres_cdc_rls` extension settings as v1. A channel keeps the driver it joined with, so turning the flag on affects new joins only and both trees can run for one tenant. v1 is untouched and stays the default, so it can be deleted whole once v2 is the default. The two meet only where the driver is chosen and where a tenant's CDC trees are stopped. The tenant migration with the v2 SQL functions sits at the tail of `Realtime.Tenants.Migrations`; it only creates new functions and alters nothing v1 uses.

| | v1 (`Extensions.PostgresCdcRls`) | v2 (`Realtime.PostgresChanges`) |
| --- | --- | --- |
| Output plugin | wal2json | pgoutput, protocol 1 |
| How it reads | SQL calls on a timer | a replication connection that streams the slot |
| Decoding | in Postgres | in Elixir (`PostgresChanges.Pgoutput`) |
| Subscriptions | rows in `realtime.subscription` | ETS table owned by the tenant's tree |
| Filters | per subscriber, in `realtime.list_changes` | once per filter set, in `realtime.decode_batch` |
| RLS | per change and subscriber, in `realtime.apply_rls` | per group, batched in `realtime.check_rls_batch` |
| Where RLS runs | the poller's connection | the tenant's `Connect` pool only, several calls at a time, possibly on another node |
| Delivery | PubSub broadcast of each change to a tenant topic | PubSub, one topic per subscription id, one message per node, ordered per tenant |
| Slot name | `slot_name` | `slot_name` + `_v2`, so both trees can run for one tenant |

v1, then v2:

```mermaid
flowchart LR
    CH["Channel"] -->|"insert"| SUB[("realtime.subscription")]
    RP["ReplicationPoller<br/>(timer)"] -->|"realtime.list_changes"| DB[("Tenant Postgres<br/>wal2json slot")]
    DB -->|"rows already filtered<br/>and RLS-checked"| RP
    SUB -.->|"read inside list_changes"| DB
    RP -->|"PubSub broadcast"| NODES["Subscriber nodes"]
    NODES --> CL["Client"]
```

```mermaid
flowchart LR
    CH["Channel"] -->|"subscribe"| SUBS["Subscriptions"]
    SUBS -->|"validate"| DB[("Tenant Postgres")]
    SUBS -->|"insert entry + node,<br/>bump version"| ETS[("ETS: subscriptions")]
    SUBS -->|"subscribed"| SM["SubscriptionManager<br/>(monitors channels)"]
    DB -->|"pgoutput stream"| RC["ReplicationConnection"]
    ETS -->|"subscribed relations,<br/>read when the version changes"| RC
    RC -->|"batch"| W["BatchWorker"]
    W -->|"ack after delivery"| RC
    ETS -->|"subscriptions"| W
    W -->|"settle, decode_batch,<br/>check_rls_batch per group"| POOL["Connect pool"]
    POOL --> DB
    W -->|"rows, split by<br/>the entry's node"| D["Realtime.PubSub<br/>(topic per subscription id)"]
    D --> CL["Client"]
```

## Process tree

Every node starts `Realtime.PostgresChanges.Supervisor` from `Realtime.Application`. A tenant's tree, `PostgresChanges.WorkerSupervisor`, runs once in the cluster, registered in a v2 `:syn` scope (`PostgresChanges.scope/1`, sharded like v1's but with its own names). It starts on the node `Realtime.Nodes.launch_node/3` picks for the tenant's region, the same placement v1 uses.

```mermaid
flowchart TB
    subgraph EVERY["Every node: PostgresChanges.Supervisor"]
      TS["TaskSupervisors<br/>(partitioned per tenant)"]
      VAL["Validations<br/>(5 s cache)"]
      BUD["StreamBudget<br/>(node bytes, start permits)"]
      DYN["DynamicSupervisor<br/>(20 partitions)"]
    end
    subgraph OWNER["Owner node, per tenant"]
      WS["WorkerSupervisor<br/>registered in :syn"]
      W["BatchWorker<br/>significant, transient"]
      SM["SubscriptionManager<br/>significant, transient"]
      ETS[("ETS: subscriptions,<br/>subscriber pids")]
      RC["ReplicationConnection<br/>unlinked, monitored"]
      WD["Watchdog<br/>linked to the connection"]
    end
    FS["FastlaneSender node subscriber<br/>(every node, started by Realtime.Application)"]
    CONN["Tenants.Connect pool<br/>(its own node)"]
    DYN --> WS
    WS --> W
    WS --> SM
    WS --- ETS
    W -.-> RC
    RC --- WD
    RC -.->|"bytes, start permit"| BUD
    W -.->|"batch queries, RLS checks"| CONN
```

`WorkerSupervisor` owns two ETS tables, so they survive either child restarting: `subscriptions` (the entries, each with its subscriber's node, plus a version counter) and `subscribers_pids` (channel pid to subscription ids and monitor, so the manager can clean up when a channel exits and monitor again after a restart). Both children are `transient` and `significant`, with `auto_shutdown: :any_significant`. A child that stops with `{:shutdown, _}` is not restarted and takes the tree down; a child that crashes is restarted, up to 10 times in 60 s. The tree is `temporary` under the dynamic supervisor, so only channels subscribing again restart it.

The `BatchWorker` holds a Postgrex connection (application name `realtime_rls`) for the version check and the publication's tables. It starts the `ReplicationConnection`, authorizes and emits each batch it gets, and tells the connection what to acknowledge. The `ReplicationConnection` is a `Postgrex.ReplicationConnection` (`realtime_postgres_changes`) that creates a temporary pgoutput slot and streams it. The worker starts it unlinked and monitors it, and it monitors the worker and disconnects when the worker goes. A `Watchdog` linked to the connection checks every 5 minutes that it answers, that its slot is alive, and that the slot's lag stays under half of `max_slot_wal_keep_size`. The `SubscriptionManager` holds a small pool (`realtime_subscription_manager_pub`, 5 s `statement_timeout`) for validating subscriptions. It monitors subscriber processes, publishes `manager`, `subs_pool` and `subscriptions_table` in the tree's `:syn` meta, and decides when the tree stops. `Realtime.Application` starts `FastlaneSender` on every node right after `Realtime.PubSub` (`PostgresChanges.Supervisor` starts earlier). It subscribes to the node's `postgres_changes_v2` topic, which fans out changes other nodes send.

A channel's subscribe calls `PostgresChanges.handle_connect/1`, which looks the tenant up in `:syn`. With no tree, it asks the launch node to start one and returns `nil`, and the channel retries. The worker writes `poller: :ready` into the meta once its connection streams, or once it finds the publication empty, so a channel is not told it is subscribed before its changes can be read. An unsupported or unreadable server version, or no free replication connection after 6 tries, writes `{:error, message}` instead. Once the meta holds `poller: :ready` and a manager pid, `handle_connect/1` returns the manager, its pool and the subscriptions table.

The worker stops with `{:shutdown, reason}` when it cannot connect or after too many consecutive failures. The subscription manager stops with `{:shutdown, reason}` when it cannot connect, and calls `PostgresChanges.handle_stop/3` after 10 minutes with no subscribers, when the tenant's driver is no longer v2 (`{:shutdown, :driver_changed}`), or when `Tenants.Rebalancer` says the tree runs in the wrong region. `Realtime.Operations.rebalance/0` looks the tenant up in the v1 scope and then the v2 scope and stops both drivers' trees; so do a tenant update that restarts the database connection (`Realtime.Api`) and the dashboard's tenant page. When the tree's `:syn` registration goes, `Realtime.SynHandler` broadcasts `postgres_cdc_down` on the tenant's down topic, as for v1. Each channel subscribes again, which starts a new, empty tree on whichever node placement picks, and the channels refill it.

## Lifecycle of a change

```mermaid
sequenceDiagram
    participant DB as Tenant Postgres
    participant RC as ReplicationConnection
    participant W as BatchWorker
    participant POOL as Connect pool
    participant D as PubSub (channel's node)
    participant C as Client

    DB-->>RC: pgoutput stream (begin, relation, changes, commit)
    RC->>RC: keep committed changes to subscribed relations
    RC->>W: batch (after a 10 ms window, one at a time)
    W->>W: decode pgoutput, group subscribers
    W->>POOL: settle: are the batch's transactions visible?
    W->>POOL: realtime.decode_batch (values, filter sets, keys)
    W->>POOL: realtime.check_rls_batch, N calls at a time
    POOL-->>W: visible changes per check
    W->>D: rows, once every check answered
    W->>RC: batch_done, then ack once the rows went out
    RC->>DB: standby status (flush = acknowledged position)
    D->>C: fastlane frame to the transport
```

1. **Stream.** `PostgresChanges.ReplicationConnection` streams the slot with protocol version 1 in text mode and never runs a query while streaming. It keeps a transaction's inserts, updates and deletes to subscribed relations, read from the subscriptions table when its version changes, and drops the rest. It keeps relation messages, since pgoutput sends each one only once per session, and starts each batch with the relations its changes need.
2. **Batch.** Committed transactions wait `POSTGRES_CDC_COMMIT_WINDOW_MS` for more, then go to the worker as one batch of at most `POSTGRES_CDC_STREAM_BUFFER_BYTES`. One batch is in flight at a time. A transaction larger than the buffer goes out in parts, each starting with its BEGIN; only the part holding the commit carries the commit's LSN.
3. **Decode.** `PostgresChanges.Pgoutput.decode/2` parses messages with the shared `Realtime.Adapters.Postgres.Decoder` (also used by broadcast from database) and turns them into the wal2json-shaped JSON `realtime.decode_batch` takes.
4. **Settle.** A commit reaches the stream before its writer leaves the proc array, so its rows can still be invisible. `Replications.settle/3` asks in one query whether every transaction of the batch is visible, for the catalog fingerprint of its relations, and whether `synchronous_standby_names` is set. Until every transaction is visible the worker asks again after 1 ms, doubling up to 50 ms, and logs `CdcVisibilityWait` once a batch has waited 5 s. The fingerprint changes with columns, grants, primary key or policies, so such a change is noticed on the next batch.
5. **Authorize.** `Authorizer.prepare/6` builds the plan and `Authorizer.Delivery.deliver/4` runs it. See [The authorizer](#the-authorizer).
6. **Emit.** Once every check has answered, `Authorizer.Rows` builds rows in the shape `realtime.apply_rls` returns and hands them to `Emitter.emit_rows/5` in a task. Each row is encoded once. When the cluster has other nodes, the subscription ids are split by the node stored in each subscription entry, which the worker already holds, so emitting does no ETS lookup.
7. **Dispatch.** Each channel subscribes to one `Realtime.PubSub` topic per subscription id, `postgres_changes_v2:<tenant>:<id>`, with `FastlaneSender` as its sender. For the local node, `FastlaneSender.deliver/4` runs in the emit task and broadcasts the change locally to each id's topic. For another node, the emit task hands the change to the tenant's remote sender, a process the worker starts, which sends it once to that node with `TenantBroadcaster.pubsub_direct_broadcast/5` on the node's `postgres_changes_v2` topic. That node's `FastlaneSender` subscriber then calls the same function there. A JSON serializer encodes a frame template once per change and fills in each channel's topic and ids; a channel whose bindings match the same change gets one frame naming every matched id. Fan-outs of 1,000 ids or more are split across tasks, and `FastlaneSender.deliver/4` returns once every send is done.
8. **Acknowledge.** When `Authorizer.Delivery.deliver/4` returns, the worker sends `{:batch_done, ref}` and the connection hands over the next batch. Once that batch's emit task has finished, which starts only after the previous batch's, the worker sends `{:ack, lsn}`, and the connection reports that position as flushed in its next standby status, sent at least every `min(10 s, wal_sender_timeout / 3)`. While nothing is buffered or in flight, the acknowledgement follows the server's position, so a slot that only sees other tables' WAL lets it go.

### Ordering and delivery guarantees

- Across batches, order is kept. Batches are authorized one at a time, and a batch's emission waits for the previous batch's. A task still running after the 30 s check timeout is killed and counted as `delivery_failed`.
- Within a batch, rows go out together in WAL order once every check has answered, so a slow policy delays the whole batch for every subscriber of the tenant.
- Between nodes, order is kept per tenant. The gen_rpc PubSub adapter keeps a sender's messages in order, and every change a tenant sends to other nodes leaves from its one remote sender. The receiving node fans each change out in the PubSub worker that got it, before the next one.
- Delivery is at most once. The slot is temporary, so when the connection drops, what it buffered and the batch the worker held are lost (`connection_lost`) and the new slot starts at the server's current position. A check is run again once if its call times out or loses its connection. Beyond that, a failed check, decode or send is not retried; it is counted in [`undelivered`](#undelivered-reasons). Changes committed while a tenant has no slot (the tree is stopped or restarting, or the publication is empty) are not delivered.

## Streaming and back-pressure

WAL that Realtime has not delivered stays in Postgres rather than in Realtime's memory. The connection acknowledges a position only once the batch holding it went out, and stops reading when it holds as much as it may.

```mermaid
flowchart TD
    MSG["Message from the stream"] --> KEEP{"Change to a<br/>subscribed relation?"}
    KEEP -->|"no"| SKIP["Drop it; acknowledge the<br/>transaction when idle"]
    KEEP -->|"yes"| BUF["Buffer the transaction"]
    BUF --> CUT{"Commit window over or<br/>buffer full, nothing in flight?"}
    CUT -->|"yes"| SEND["Batch to the worker"]
    CUT -->|"no"| FULL
    SEND --> FULL{"Buffer full with a batch<br/>in flight, or node over budget?"}
    FULL -->|"no"| MSG
    FULL -->|"yes"| PAUSE["Pause: stop reading the socket"]
    PAUSE -->|"batch_done, or the node<br/>drops below 3/4 of its budget"| MSG
```

**Per tenant.** A connection holds at most `POSTGRES_CDC_STREAM_BUFFER_BYTES` of changes. When its buffer is full and a batch is in flight, it pauses: it stops reading the socket, so TCP pushes back and the walsender waits. It resumes when the worker answers `batch_done`. While paused it still sends its standby status on its timer, so the server does not time it out.

**Per node.** `PostgresChanges.StreamBudget` counts the bytes every connection on the node holds, buffered and in flight. Over `POSTGRES_CDC_NODE_BUFFER_BYTES`, a connection with changes buffered pauses and registers with the budget, which wakes it once the node is below three quarters of the limit. A connection with nothing buffered keeps reading, so every tenant makes progress; the node can go over the limit by at most one transaction per connection. Bytes a connection held are given back when it exits. Each pause is counted in `realtime_postgres_changes_stream_paused_total` by reason.

**Starting.** A node restart or rebalance would otherwise create every tenant's slot at once. Before starting its connection, the worker asks `StreamBudget` for a start permit, after a random delay of up to `POSTGRES_CDC_STREAM_START_JITTER_MS`. At most `POSTGRES_CDC_STREAM_STARTS` connections on a node create their slot at the same time. The worker waits for the permit as a message, so it keeps answering while it waits, and gives the permit back once its connection streams or fails.

**No free walsender.** When `max_wal_senders` or `max_replication_slots` is reached, the connection fails with 53300 or 53400, logs `PostgresChangesNoWalSender` and counts it in `realtime_postgres_changes_no_wal_sender_total`. The worker retries with backoff. After 6 failures it writes `poller: {:error, "No free replication connection for Postgres Changes"}`, so joins fail with that message, and keeps retrying until a connection is free.

The worker lists the publication's tables when it starts. With an empty publication it starts no connection, since the slot would hold WAL for nothing, and lists them again every 60 s. A publication that empties while streaming keeps its connection.

### Synchronous standby

If `synchronous_standby_names` names the connection's application name (or is `*`), Postgres can count the connection as a synchronous standby, and a commit can wait for it to acknowledge. Acknowledging only after delivery would then never release the commit, since the commit's rows stay invisible until it is released, and acknowledging what it received would release commits no real standby has.

So the worker sends the connection a cap. When its walsender streams, and then every 60 s, or every second while `synchronous_standby_names` is set, it reads `pg_stat_replication` on the `Connect` pool:

- When no commit can wait for the connection, the cap is `nil` and acknowledgements follow delivery.
- When the connection is a candidate, the cap is the lowest position the other candidates have flushed, leaving out Realtime's own replication connections. The connection acknowledges what it received up to the cap, whatever has been delivered, so a commit is released once a real standby has it, and never by Realtime alone. With no other candidate the cap is 0 and nothing is acknowledged.

The connection acknowledges nothing until its first cap arrives. A batch whose settle query reports a standby the worker did not know about triggers a check at once. A failed check logs `SynchronousStandbyCheckFailed`, keeps the last cap and is retried a second later. On OrioleDB a synchronous standby is logged (`SyncStandbyUnsupported`) and batches are authorized without waiting until they are visible.

## Subscribing

```mermaid
sequenceDiagram
    participant CH as RealtimeChannel
    participant PS as PubSub (channel's node)
    participant PC as PostgresChanges
    participant SUBS as Subscriptions (tree's node)
    participant DB as Tenant Postgres
    participant SM as SubscriptionManager

    CH->>CH: PostgresCdc.driver(tenant), kept for the channel's life
    CH->>PS: subscribe to each subscription id's topic (handle_subscribe)
    CH->>PC: handle_connect
    PC-->>CH: nil while the tree starts (retry), or manager, pool, table
    CH->>PC: handle_after_connect (parse params)
    PC->>SUBS: create_in_memory on the pool's node (GenRpc when remote)
    SUBS->>DB: publication tables + realtime.check_subscription (cached 5 s)
    SUBS->>SUBS: record node, insert entries, bump version
    SUBS->>SM: subscribed (channel pid, id)
    SM->>SM: monitor the channel
    PC-->>CH: ok, push "subscribed" system message
```

`Subscriptions.parse_subscription_params/1` is v1's parser, called through a delegate until v1 is removed. It parses `event`, `schema`, `table`, `filter` and `select`. Filters are comma-separated and ANDed, and `not.` negates. The operators are `eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `in`, `like`, `ilike`, `is`, `match`, `imatch` and `isdistinct`. `select` is not allowed on a `*` schema or table. Malformed params fail the join with no retry.

A subscription covers the publication's tables that match `schema` and `table`, where `*` matches any. For each table, `realtime.check_subscription` checks that the claims carry a role that exists and that the role can select every filter column and selected column. It checks each filter value against the column type: `in` lists of at most 100 values, `is` only with `null`, `true`, `false` or `unknown` (and a boolean column unless `null`), `like` patterns that do not end in an escape, regular expressions that compile, and operators that exist for the type. A role that is not a string is rejected before any SQL. `PostgresChanges.Validations` caches results for 5 s per publication, role and params, so a burst of joins makes one call. Validation is all or nothing: if any entry fails, the whole call fails and the channel's earlier entries for those ids are removed, so old claims stop receiving. A resubscribe drops entries the new params no longer cover.

Each entry is keyed `{subscription_id, relid, {filters, action_filter, selected_columns}}`, mirroring `realtime.subscription`'s unique index. Every write bumps a version counter, and the worker's subscription map, the authorizer's grouping and the connection's set of subscribed relations cache on it. The subscriber's node is recorded before the entry is visible to the worker. Database timeouts while subscribing count against the tenant's subscription-errors rate counter, sized by `subcriber_pool_size`. Over the limit, subscribes fail with `PostgresChangesDatabaseTimeout` without reaching the database, as in v1. If the counter cannot be read, they fail with `RateCounterError`.

When a channel process exits, the manager removes its entries. If the reason is `:noconnection` (its node dropped), the entries stay for 15 s and are kept if the channel subscribes again. When the publication's table list changes, the manager clears every entry and tells each channel to subscribe again.

## The authorizer

The authorizer decides which subscriber sees which change with as few RLS calls as possible, and fails closed.

```mermaid
flowchart TD
    IN["Decoded changes +<br/>subscriptions"] --> LAY["Layout, cached per<br/>subscriptions version"]
    LAY --> DEC["realtime.decode_batch:<br/>values, filter sets, keys"]
    DEC --> JOBS["Jobs and shared row sets<br/>per relation"]
    JOBS --> SIZE["Sizing: split into calls<br/>by learned cost"]
    SIZE --> CALLS["check_rls_batch calls"]
    CALLS --> EMIT["Emit the batch's rows in WAL order"]
    CALLS -.->|"timeout or lost connection:<br/>once more, in smaller calls"| SIZE
    CALLS -.->|"error"| FAIL["Fail closed for those checks,<br/>count undelivered"]
```

### Groups, checks and classes

`Authorizer.Layout` works on the subscriptions of the batch's relations, and the worker caches the result by subscriptions version and relations. A **group** is the subscribers of one relation with the same claims key and filters; it keeps each member's action filter and selected columns for emission. The claims key is the role plus the claims the relation's policies read, when `PostgresChanges.PolicyClaims` can work them out, and the whole claims JSON otherwise. There is one **check** per `(relation, claims key)`, so groups that differ only in filters share one. A **class** is the groups of one relation with the same actions, filter set and primary key error; which changes pass is worked out once per class.

On a table without a primary key, or for a role that cannot select every primary key column, a group gets no RLS check. Its inserts and updates go out as a row with error `Error 400: Bad Request, no primary key` or `Error 401: Unauthorized` and no record. Its deletes still go out, with the key columns the role can see (none on a table without a primary key).

`PolicyClaims.read/2` reads every policy of the relation, and of tables those policies reach, from `pg_policy` and `pg_depend`. It accepts only shapes it understands: `request.jwt.claims` read by key, `request.jwt.claim.<key>`, `auth.jwt() ->> 'key'`, built-in functions, and Supabase's `auth.uid()`, `auth.role()` and `auth.email()` when their definitions match the known ones. Anything else gives `:all`, which compares whole claims; a query error does the same and logs `RlsClaimKeysFailed`. A wrong answer would put two users with different access in one group. Policies it cannot read cost more checks but never share a check between users who may differ.

`Authorizer.Relations` reads, per relation: RLS on or off, column types, primary key, and which subscriber roles can select each column. The result is cached until the catalog fingerprint changes, and for at most 1 s, because a grant that reaches a role through membership in another role does not change the fingerprint.

### Decoding and filters

`realtime.decode_batch` takes the batch's changes as JSON plus the distinct filter sets. For each change it returns the new and old values, cast to their types by `realtime.cast_value`, the primary key values, and which filter sets the change passes. Filters compare the values the WAL carried; for a delete, the old row. Equality filters are answered with one hash join per column (`realtime.equal_values`), the others with v1's `realtime.check_equality_op`, once per change and filter. That product is what a bulk write to a table with many such filters makes large, so a batch goes in several calls of at most 250,000 comparisons each. A `json` value that `jsonb` can't hold, such as one with `\u0000`, is delivered as a string.

`decode_batch`, the catalog read and the settle query run on the `Connect` pool when it is on this node, and on the worker's own connection otherwise. A call `decode_batch` rejects, for example because a filter's value no longer fits its column's changed type, runs again once per relation. A relation rejected on its own loses its changes in that call (`DecodeBatchFailed`, undelivered `decode_failed`); every other relation's are delivered.

### Running checks

`Authorizer.Checks.Jobs` turns classes into jobs per relation, asked by primary key. Checks about the same changes share one row set, encoded once. `Authorizer.Checks.Sizing` splits jobs into calls. A unit is one subscriber's check of one change. The first call for a relation holds up to 1,000 units. After that, each relation's cost per unit is kept as a moving average and calls are sized to take about 5 s, a fifth of the statement timeout. A call that times out counts as having cost its timeout, and its checks and those still queued are split by that cost before they run, so an expensive policy still answers. A check asked about more changes than fit in one call is split by changes and its answers are joined. Work is spread so each connection gets about one call. A relation whose checks take 1 ms or more per unit logs `RlsPolicySlow`, at most once a minute.

Policies run only on the tenant's `Tenants.Connect` pool, `max(db_pool - 1, 1)` calls at a time, leaving one connection for joins when there is more than one. If that pool is on another node, each call goes there in its own `GenRpc` call and comes back with its answers and cost. If one fails, its checks fail closed (`RlsRemoteCheckFailed`, undelivered `remote_check_failed`). If no `Connect` pool is up, the worker logs `RlsPoolUnavailable` and retries the batch with the normal backoff for as long as that lasts, holding it unacknowledged, so nothing is lost.

Each call runs in a transaction that does `SET LOCAL statement_timeout` (25 s) and then calls the SQL function, with a 30 s client timeout. The function catches an error in one check, so the others still answer. Any other error, a cancel included, fails the call. A call that timed out or lost its connection runs once more, which is safe because checks only read.

### Inserts, updates and deletes

Inserts and updates use `realtime.check_rls_batch`. For each check it switches to the subscriber's role, sets the claims, and asks which of the changes' primary keys it can select from the table. The table's own SELECT policies decide, against the row as it is when checked, as in v1. A policy that reads another table sees that table as it is when checked. Filters compare the values the WAL carried. Tables without RLS need no check; every matching subscriber gets every change.

Deletes are not RLS-checked, since the row is gone and its policies can't be asked about it. On a table with RLS, every subscriber whose filters and action match gets the delete with only the primary key, whatever the replica identity, as in v1. Without RLS the old row carries what the WAL did: every column with replica identity `FULL`, otherwise the key.

Column privileges, selected columns and the primary key decide each row's columns. pgoutput protocol 1 does not send generated columns, so they are in neither records nor old records. Unchanged TOAST values are not in the WAL's new row. With replica identity `FULL` they are taken from the old row; without it they are missing from the record. Filters on an update read only the new row, with or without `FULL`, so a filter on a TOAST column does not match an update that left that column unchanged. A record whose decoded change is larger than `poll_max_record_bytes` keeps only values of 64 bytes or less, never NULLs, and carries `Error 413: Payload Too Large`, as in v1.

A row inserted or updated and then deleted before its check runs is no longer in the table, so no one gets that insert or update. The delete is still delivered.

### Emission and errors

Once every call has returned, `Authorizer.Delivery` emits the batch's rows in one task, so the worker can take the next batch while they go out. Errors fail closed:

| Failure | Effect |
| --- | --- |
| One check raises inside a call | The call reruns each check on its own. The failing check's subscribers get nothing from the batch; the others are answered. |
| A whole call fails, or its second attempt times out or loses its connection | Every check in that call gets nothing (`RlsCheckFailed`, undelivered `rls_check_failed`). |
| A call to the remote node fails | Its checks get nothing (undelivered `remote_check_failed`). |

## SQL functions

All come from the tenant migration `Realtime.Tenants.Migrations.PostgresChangesV2` and are owned by `supabase_realtime_admin`. `EXECUTE` is revoked from `public`, `anon`, `authenticated` and `service_role`, because they take claims as an argument. None is `SECURITY DEFINER`, so they run as Realtime's database user. `check_rls_batch` switches role itself with `set_config('role', ..., true)`, which is local to the transaction. The functions reuse v1's types and helpers (`realtime.user_defined_filter`, `realtime.equality_op`, `realtime.check_equality_op`, `realtime.to_regrole`) unchanged.

### `realtime.check_rls_batch(entity, row_sets, check_ids, roles, claims, set_ids, subs)`

Runs many checks on one relation in one round trip, each seeing exactly what a `SELECT` by that user would see. It takes a relation; row sets (JSON arrays of `{i: change index, k: primary key values}`); and parallel arrays giving each check its id, role, claims JSON and row set. `subs` gives `request.jwt.claim.sub` when the relation's policies read it, and is NULL otherwise. It returns rows of `(check_idx, visible int[])`, and a warning for each check that failed. Any other error is raised.

It builds one prepared statement per connection that joins the asked keys to the table by primary key. Keys are cast before the join so the primary key index is used under RLS. For each check it sets `role`, `request.jwt.claims` and, when needed, `request.jwt.claim.role` and `request.jwt.claim.sub`, then runs the statement. All settings are reset at the end. The function has `jit = off`, since an expensive policy's plan would otherwise be JIT-compiled on every check.

### `realtime.decode_batch(changes, filter_sets)`

Casts values with Postgres's own types and runs every filter once per filter set rather than once per subscriber. Takes the decoded changes as a JSON array and the distinct filter sets as `[{relid, filters}]`. Returns, per change, the index, new names and values, old names and values, primary key values, and the indexes of the filter sets it passes. A failure is one row with index `-1` and the error message. Its helpers: `realtime.cast_value(val, type_)` turns a text value into `jsonb` of its type, with fast paths for common types and a dynamic cast for the rest; `realtime.equal_values(type_, lefts, rights)` returns the pairs of values that are equal as the given type, so `eq` filters become one join.

### `realtime.check_subscription(entity, claims, filters, selected_columns)`

The read-only counterpart of v1's `realtime.subscription_check_filters` trigger, for subscriptions not stored in a table. Takes one table, the claims, the parsed filters and the selected columns. Returns the normalized filters and selected columns as JSON, sorted so equal subscriptions compare equal, and raises on anything invalid.

## Failure handling

A failed version check, failed connection start, stopped connection or failed batch query is retried with randomized exponential backoff from 100 ms to 5 s. After 6 consecutive failures the worker stops with `{:shutdown, :max_retries_reached}` (`ReplicationPollerMaxRetriesReached`); the tree stops and channels subscribe again, starting a new one. The count resets once a connection streams or a batch is delivered. A slot that still exists under another backend (`duplicate_object`) is retried, and from the fifth consecutive failure the worker terminates that backend before retrying. A missing `Connect` pool doesn't count towards the 6.

A batch query that fails before the checks run (settle, the catalog read, or the `decode_batch` query itself) is retried with the same batch, which stays unacknowledged. Changes that `decode_batch` rejects are dropped instead, as they would fail the same way every time. When the connection stops, the worker logs `PoolingReplicationError`, counts the batch it held as `connection_lost` (or `slot_lag` when the watchdog stopped it for lag), and starts a new connection with a new slot. When the worker stops with retries exhausted or crashes, the connection counts what both of them held. The watchdog stops a connection that does not answer within a minute (`ReplicationConnectionWatchdogTimeout`), whose slot is gone or inactive (`ReplicationSlotNotAlive`), or whose slot lags by more than half of `max_slot_wal_keep_size` (`ReplicationSlotLagTooHigh`).

v2 requires Postgres 15.3+: before 15.3 pgoutput leaks a relcache callback each time a session starts decoding. On older servers the worker creates no slot. It writes `poller: {:error, message}` to the meta and stays idle, so joins fail with that message (`PostgresChangesUnsupportedVersion`) until the tree stops for lack of subscribers.

### `undelivered` reasons

`realtime_postgres_changes_undelivered_total` counts batches, calls or changes that did not reach some subscribers. Any value means subscribers missed changes.

| Reason | Counted per | Meaning |
| --- | --- | --- |
| `decode_failed` | relation and call | `realtime.decode_batch` can't read a relation's changes or filters. Its changes in that call were dropped. |
| `connection_lost` | batch | The replication connection dropped, or the worker gave up or crashed, while the batch was buffered or held by the worker. |
| `slot_lag` | stop | The watchdog stopped the connection because its slot lagged too far; what the slot held is lost. |
| `rls_check_failed` | call | RLS checks failed or timed out; those subscribers got nothing from the batch. |
| `remote_check_failed` | remote call | Checks on the `Connect` pool's node failed. |
| `delivery_failed` | emit task | An emit task crashed, or was still running when the next batch needed it done. |
| `send_failed` | channel | A frame could not be encoded for a channel. |
| `fanout_timeout` | channel | A parallel fan-out chunk took longer than 15 s. |

## Configuration

Feature flag, per tenant through `Realtime.FeatureFlags`:

| Flag | Effect |
| --- | --- |
| `postgres_changes_pgoutput` | A tenant on `postgres_cdc_rls` uses Postgres Changes v2 for new joins. When it is turned off, the subscription manager stops the v2 tree at its next check (every 60 s) with `{:shutdown, :driver_changed}`, and the channels subscribe again on v1. |

Environment variables (see [ENVS.md](ENVS.md)):

| Variable | Default | Effect |
| --- | --- | --- |
| `POSTGRES_CDC_COMMIT_WINDOW_MS` | 10 | How long a connection gathers commits after the first one before it hands them over. |
| `POSTGRES_CDC_STREAM_BUFFER_BYTES` | 2097152 (2 MiB) | Most bytes a connection holds, and the most one batch carries. |
| `POSTGRES_CDC_NODE_BUFFER_BYTES` | 536870912 (512 MiB) | Most bytes all connections on a node hold together before those with changes buffered pause. |
| `POSTGRES_CDC_STREAM_STARTS` | 20 | How many connections on a node create their slot at once. |
| `POSTGRES_CDC_STREAM_START_JITTER_MS` | 1000 | Longest random delay before a connection starts. |
| `POSTGRES_CDC_SCOPE_SHARDS` | 5 | Number of `:syn` scopes. v1 and v2 each have this many. |
| `SLOT_NAME_SUFFIX` | none | Appended to the slot name after `_v2`. |

Tenant settings, from the `postgres_cdc_rls` extension shared with v1:

| Setting | Default | Use in v2 |
| --- | --- | --- |
| `publication` | `supabase_realtime` | Tables that can be subscribed to, and what the slot streams. |
| `slot_name` | `supabase_realtime_replication_slot` | Base of the slot name. The worker adds `_v2`. |
| `poll_max_record_bytes` | 1048576 | Size above which a record is trimmed and carries error 413. |
| `db_pool` | unset | Size of the `Connect` pool. v2 runs `max(db_pool - 1, 1)` RLS calls at a time on it. With 1, every batch query and check shares the one connection. |
| `subcriber_pool_size` | 4 | Limit of the subscription-errors rate counter. |
| `region` | | Where the tree is placed. |

`poll_interval_ms` and `poll_max_changes` are only read by v1.

## Observability

The v2 metrics are listed in [OBSERVABILITY_METRICS.md](OBSERVABILITY_METRICS.md#postgres-changes-v2-metrics). Per tenant they cover batch decode and settle duration, worker stops, crashes and failures, connection start failures, stream pauses, missing walsenders, subscribers and `undelivered`. Globally they cover `undelivered` by reason and fastlane template fallbacks. Each emitted row counts its subscription ids towards the tenant's existing `realtime_channel_db_events`. The metric and `:syn` names still say `poller`, as they did before the worker streamed.

Log codes are in [ERROR_CODES.md](ERROR_CODES.md). `DecodeBatchFailed`, `RlsCheckFailed`, `RlsRemoteCheckFailed`, and `RlsDeliverFailed` mean subscribers missed changes. `RlsPolicySlow` and `RlsClaimKeysFailed` point at a tenant's policies. `CdcVisibilityWait` and `SynchronousStandbyCheckFailed` concern commits that wait for a synchronous standby, and `PostgresChangesNoWalSender` a database out of replication connections.

## Code map

Paths are under `lib/realtime/postgres_changes/` and tests under `test/realtime/postgres_changes/` unless stated otherwise.

| Module | Responsibility | Tests |
| --- | --- | --- |
| `Realtime.PostgresChanges` (`lib/realtime/postgres_changes.ex`) | The driver: `handle_connect`, `handle_after_connect`, `handle_subscribe`, `handle_stop`; starting trees; `:syn` scopes; `undelivered` telemetry | `test/realtime/postgres_changes_test.exs` |
| `Supervisor`, `WorkerSupervisor` | Per-node processes; the per-tenant tree and its ETS tables | `supervisor_test.exs` |
| `BatchWorker` | Version check, starting the connection, settling, authorizing and acknowledging batches, the synchronous standby cap, retries | `batch_worker_test.exs` |
| `Emitter` | Encodes each row once and hands it to this node's and the other nodes' senders, rate counting | `emitter_test.exs` |
| `ReplicationConnection` | Temporary slot, streaming, batches, pause and resume, acknowledgements | `replication_connection_test.exs` |
| `StreamBudget` | Node-wide byte budget and start permits | `replication_connection_test.exs` |
| `Tenants.ReplicationConnection.Watchdog` (`lib/realtime/tenants/replication_connection/watchdog.ex`) | Health, slot and lag checks, shared with broadcast from database | `test/realtime/tenants/replication_connection/watchdog_test.exs` |
| `Replications` | Batch queries: settle, the standby cap, decoding, version check | `replications_test.exs` |
| `Pgoutput` | Builds `decode_batch` input from messages parsed by `Realtime.Adapters.Postgres.Decoder` | `pgoutput_test.exs`, `test/realtime/postgres_decoder_test.exs` |
| `Authorizer` | Builds a batch's plan: relations, layout, `decode_batch` calls and dropping what they reject | `authorizer/*_test.exs`, `test/support/authorizer_case.ex` |
| `Authorizer.Layout` | Groups, checks, classes, emission shapes | `authorizer/claims_grouping_test.exs`, `authorizer/emit_test.exs` |
| `Authorizer.Relations` | Catalog read and cache per relation, primary key errors | `authorizer/authorize_test.exs`, `replications_test.exs` |
| `Authorizer.Checks` | Runs checks on the local or remote pool, retries a call once | `authorizer/checks_test.exs`, `authorizer/hardening_test.exs` |
| `Authorizer.Checks.Jobs` | Jobs and shared row sets | `authorizer/hardening_test.exs` |
| `Authorizer.Checks.Call` | One SQL call, its timeout and its answers | `authorizer/checks_test.exs` |
| `Authorizer.Checks.Sizing` | Splitting calls by learned cost and by changes, slow policy log | `authorizer/checks/sizing_test.exs` |
| `Authorizer.Delivery` | Running a batch's checks, then emitting its rows in one task, and waiting for that task | `authorizer/emit_test.exs`, `authorizer/deletes_test.exs` |
| `Authorizer.Rows` | Rows in `apply_rls` shape: columns, errors, 413 trimming | `authorizer/authorize_test.exs` |
| `PolicyClaims` | Which claims a relation's policies read | `policy_claims_test.exs`, `authorizer/claims_grouping_test.exs` |
| `Subscriptions`, `Validations` | Param parsing (delegated to v1), validation and its 5 s cache, the ETS table and its version | v1's `test/extensions/postgres_cdc_rls/subscriptions_test.exs` (parsing), `authorizer/subscribe_test.exs`, `validations_test.exs` |
| `SubscriptionManager` | Subscriber monitors, publication changes, idle, region and driver checks | `subscription_manager_test.exs` |
| `FastlaneSender` | PubSub topics per subscription id, the tenant's remote sender, the node subscriber, one encoded template per change and serializer | `fastlane_sender_test.exs` |
| Tenant migration `20261215120000_postgres_changes_v2.ex` | The SQL functions | `authorizer/*_test.exs` |
| Wiring: `postgres_cdc.ex`, `realtime_channel.ex`, `operations.ex`, `api.ex`, `tenants/cache.ex`, `dashboard/tenant_info.ex`, `prom_ex/plugins/tenant*.ex` | Driver choice, channel driver, stopping both drivers, metrics | `test/realtime/postgres_cdc_test.exs`, `test/realtime/operations_test.exs`, `test/realtime/api_test.exs`, `test/realtime_web/dashboard/tenant_info_test.exs`, `test/realtime/monitoring/prom_ex/plugins/tenant_test.exs` |
| End to end | Channels, RLS, filters, flags, node failure, latency, large backlogs | `test/integration/rt_channel/postgres_changes_v2_test.exs`, `postgres_changes_v2_distributed_test.exs` |
