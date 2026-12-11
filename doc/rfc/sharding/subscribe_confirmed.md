# Subscription to confirmed transactions only

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

The `IPROTO_SUBSCRIBE_TYPE` key is added to the `IPROTO_SUBSCRIBE` body. With
the `IPROTO_SUBSCRIBE_TYPE_CONFIRMED` type the relay sends only confirmed
transactions to the subscriber: synchronous transactions are delayed until
their confirmation is written to the source WAL, and rolled back ones and the
synchro rows (CONFIRM, ROLLBACK, PROMOTE and DEMOTE) are sent as NOPs. The
type is needed for the subscription to the cluster journal (see
[subscribing to the cluster
journal](cluster_replication.md#subscribing-to-the-cluster-journal)), but it
is not tied to the cluster and is available to any subscriber that does not
participate in the quorum.

## Motivation

The relay sends transactions to a replica right after they are written to the
WAL, including not yet confirmed ones: the replica must receive a synchronous
transaction to confirm it for the quorum. The confirmation or the rollback
comes later as a synchro row, and until then the replica keeps the
transaction in its limbo.

Some subscribers do not need unconfirmed transactions, or are harmed by them:

- A master of another replicaset receiving the cluster journal executes the
  received transactions again as transactions of its own replicaset and
  cannot roll them back on a ROLLBACK of the source (see [writing a cluster
  journal
  transaction](cluster_replication.md#writing-a-cluster-journal-transaction)).
- External WAL consumers (for example, CDC) must see only the data that will
  not be rolled back, and should not have to parse the synchro rows
  themselves.

## Protocol

A key is added to the `IPROTO_SUBSCRIBE` body:

- `IPROTO_SUBSCRIBE_TYPE` (`MP_UINT`) -- what the relay sends to the
  subscriber:
  - `IPROTO_SUBSCRIBE_TYPE_ALL` (0) -- all the rows, as now. It is the
    default.
  - `IPROTO_SUBSCRIBE_TYPE_CONFIRMED` (1) -- only confirmed transactions.

  An unknown type is rejected with `ER_ILLEGAL_PARAMS`. An enum instead of a
  flag allows adding other types later.

The `IPROTO_SUBSCRIBE_TYPE_CONFIRMED` type is allowed only for subscribers that
do not participate in the quorum of the source: anonymous replicas and cluster
journal subscribers. A replica registered in `_cluster` of the source must
receive unconfirmed transactions to confirm them, so its subscription of this
type is rejected with `ER_ILLEGAL_PARAMS`.

The response to `IPROTO_SUBSCRIBE` contains the accepted
`IPROTO_SUBSCRIBE_TYPE`. A source of an old version ignores the unknown key and
would send unconfirmed transactions, so a subscriber that did not receive the
requested type in the response closes the connection (and, for example, tries
another source).

## Relay operation

The outcome of a synchronous transaction is not visible in its rows: in the WAL
a confirmed and a rolled back transaction look the same, and the resolution
appears later as a separate synchro row. The instance limbo does not fit here:
it forgets the resolved entries, and the `confirmed_lsn` of the owner keeps
growing after a rollback and stops distinguishing a rolled back transaction from
a confirmed one. Besides, a lagging subscriber reads old xlog files whose
transactions the limbo has long forgotten or has never seen (they are older than
the last snapshot).

So the relay tracks the outcomes itself, but does not duplicate the limbo: it
stores neither transactions nor confirmations. With
`IPROTO_SUBSCRIBE_TYPE_CONFIRMED` the relay reads the WAL with two cursors:

- `xpos` -- the cursor that sends rows to the subscriber.
- `xahead` -- the cursor that reads the WAL ahead of `xpos`, decodes only row
  headers and the bodies of the synchro rows.

The relay handles transactions, not rows: the `WAIT_SYNC` and `WAIT_ACK` flags
are set only in the last row of a transaction, and CONFIRM and ROLLBACK name
the LSN of its last global row. So `xpos` reads up to the last row of the
transaction, uses that row's flags and the LSN of its last global row, then
sends or skips the whole transaction. Below a row of the origin O with LSN `l`
means such a transaction.

The relay is described by a model in Python (see [relay model](#relay-model)),
and the text below refers to it.

The algorithm does not depend on how the relay reads and sends the WAL. If the
relay is reworked to reduce the load of many subscribers on the source (see
[load on the source](cluster_replication.md#load-on-the-source)), the
algorithm is reused as is.

### Pending PROMOTE

The document assumes that PROMOTE is a synchronous operation (see
[#8095](https://github.com/tarantool/tarantool/issues/8095)): a PROMOTE
written by an elected leader (with `IPROTO_FLAG_WAIT_ACK`) is pending until
its author writes a CONFIRM with the LSN of the PROMOTE itself. Only that
CONFIRM *applies* the PROMOTE. DEMOTE and a PROMOTE without
`IPROTO_FLAG_WAIT_ACK` (written with elections off) are applied immediately.

A pending PROMOTE can also never be applied:

- a newer PROMOTE of the same origin replaces it;
- it gets *poisoned*, and its CONFIRM is refused
  (`txn_limbo_promote_entry_why_poisoned()`):
  - a PROMOTE or DEMOTE with a term not lower than its own is applied. This
    includes a PROMOTE *covered* by a chained one, which carries it in its
    confirmed vclock;
  - the confirmed vclock gets ahead of its confirmed vclock: for example, the
    previous owner confirms its transactions beyond the PROMOTE, see below;
  - its term map, the author's knowledge of the latest term of every node, is
    behind the term the limbo knows for some node, or gives a term to one node
    while another node holds it.

  The relay checks only the term and the confirmed vclock, not the term map.
  It is safe: the source never writes a CONFIRM of a poisoned PROMOTE, so the
  relay never applies it either way. The poisoning only lets the relay forget
  the PROMOTE and stop holding the xlog files for it. A PROMOTE poisoned only
  by the term map is kept until it is replaced or poisoned by the term or the
  vclock.

> Owner 1 has the sync `1:1` confirmed by `1:2`. Node 2 wins term 2 and writes
> a pending PROMOTE `2:1` with `vclock[1] = 1`. Node 1 has not learned about
> term 2 yet, and the queue is still its own while the PROMOTE is pending: the
> replicas apply and acknowledge its sync `1:3`, and it writes `CONFIRM 1:4`
> for it. Applying `2:1` would roll back the confirmed `1:3`, so its CONFIRM is
> refused. The relay drops the PROMOTE at `1:4` instead of holding the xlog
> files until the next ownership change (`test_old_owner_poisons_promote()`).

Several PROMOTEs of different origins can be pending at once, and an older one
can be applied before a newer one: an acknowledgement of the older PROMOTE can
be delayed until after the newer one is written (`test_delayed_ack()`).

### Segments

The applied ownership changes split the WAL into *segments*, each with a
single owner of the limbo queue. The model describes them in its docstring.
In short, the synchronous rows of a segment, and all its rows written while
the queue is not empty, belong to the owner; the queue is resolved by the
CONFIRMs and ROLLBACKs of the owner; and the row applying the next ownership
change resolves the whole rest of the queue. So everything a row can wait for
lies in its own segment.

The applied row confirms the synchronous rows of the segment owner up to the
*border*, with the asynchronous rows queued behind them, and rolls back the
rest from the first synchronous row above the border still in the queue, as
`txn_limbo_apply_promote()` does (`border()` in the model). The border is the
`IPROTO_LSN` of the PROMOTE or DEMOTE body when its `IPROTO_REPLICA_ID` (the
owner its author saw) is the segment owner, and 0 otherwise: an older PROMOTE,
chained by this one, was applied behind its back, and this one confirms none
of the new owner's transactions.

### Relay state

Each member is listed with what it is needed for:

- `confirmed` -- a vclock of confirmed LSNs, to find the confirmed
  synchronous transactions (rule 2) and the PROMOTEs poisoned by the
  confirmed vclock. The values only grow.
- The greatest applied term, to find the PROMOTEs poisoned by the term.
- The owner of the segment under `xahead`, to find the border of an applied
  ownership change and the origin of its rolled back interval. It is set by
  the applied ownership changes, or by the first synchronous row while
  unknown.
- Pending PROMOTEs, to recognize the CONFIRM applying one of them among the
  CONFIRMs of transactions, and to apply it: for each origin, its latest
  pending PROMOTE with its LSN, term, the owner its author saw with the LSN
  confirmed for it, and the confirmed vclock. The relay drops the poisoned
  ones, as the limbo does (`drop_poisoned()` in the model), and keeps at most
  one per origin.
- A list of rolled back intervals, to find the rolled back transactions
  (rule 1). A list is needed only to support the legacy rollback on a quorum
  timeout, otherwise one interval is enough (see [without the timeout
  rollback](#without-the-timeout-rollback)). An interval `(O, L)` covers the
  rows of the origin O from the first synchronous row with LSN not less than
  L still in the queue up to the resolving row in the WAL. The confirmed rows
  before it are sent before the interval is known: the CONFIRM resolving them
  comes before the resolving row of the interval, and `xahead` stops at it.
  The rows rolled back by an earlier interval are skipped by that interval
  (`test_promote_after_rollback()`). The interval is resolved by:
  - ROLLBACK from O with `lsn = L`;
  - the row applying an ownership change, with O being the segment owner and
    L the border plus 1.

  The asynchronous rows of O between the border and the first rolled back
  row are committed: the rollback starts from the first synchronous entry
  (`txn_limbo_queue_apply_rollback()`), and the confirmation commits the
  asynchronous entries behind the confirmed ones
  (`txn_limbo_queue_apply_confirm()`).

- The end of the skipped rows, to skip the transactions queued behind a rolled
  back one (rule 1): the resolving row of its interval, `skip_end` in the
  model.
- The holds of the GC consumer, to find `subscriber_spos` (see [retaining xlog
  files](#retaining-xlog-files)): the positions of the pending PROMOTE rows
  and of the rolled back synchronous rows, kept until the subscriber
  acknowledges the row that ended the PROMOTE or the interval.

All the intervals are in the segment of `xpos`: `xahead` passes `xpos` only
while the row under `xpos` is unresolved, and the end of its segment resolves
it. So all the intervals have the same owner. A new interval does not replace
the older ones even with a lower L: an older one ends earlier, and the rows
after its end are not in it (`test_promote_after_rollback()`).

ROLLBACK rows are written only by the rollback on a quorum timeout
(`txn_limbo_wait_complete()`). It rolls back from the first entry with a
waiting fiber, so older entries stay unresolved, and `xahead` can pass several
disjoint ROLLBACKs while `xpos` stands at such an entry
(`test_timeout_rollbacks()`). This is why the list is needed.

### Reading the WAL

`xahead` handles the synchro rows:

- CONFIRM from X with `lsn` equal to the LSN of the pending PROMOTE of X
  applies the PROMOTE. Any other CONFIRM from X confirms the rows of X up to
  `lsn`.
- ROLLBACK adds a rolled back interval.
- A pending PROMOTE is stored, replacing the previous pending PROMOTE of its
  origin. An immediately applied PROMOTE or DEMOTE is applied right away.
- Applying a PROMOTE or DEMOTE adds the rolled back interval of the segment
  owner, confirms the owner up to the border, applies its confirmed vclock as
  the limbo does, changes the segment owner, and drops the poisoned pending
  PROMOTEs. The confirmed vclock can name the rows of the previous owner above
  the border: they are in the interval, which rule 1 checks first.

The relay does not validate the synchro rows: the source writes to its WAL
only those that passed its limbo. A CONFIRM of a poisoned PROMOTE never
appears in the WAL. A late CONFIRM of a covered PROMOTE is written, but its
PROMOTE is already dropped by the relay, and the LSN it confirms is already
confirmed by the chain.

`xpos` handles the rows in order:

1. A synchronous row with LSN not less than L of a known rolled back interval
   is rolled back: `xpos` skips it and all the rows after it up to the
   resolving row of the earliest ending such interval, as they are queued
   behind it (`is_rolled_back()` in the model). An asynchronous row is not
   checked against the intervals: the asynchronous rows right after the
   border have LSN not less than L, but are committed
   (`test_async_after_border()`). The interval is removed from the list when
   `xpos` passes its resolving row. This rule goes first, see below.
2. A synchronous row of the origin O with LSN `l <= confirmed[O]` is sent.
3. A synchronous row with `l > confirmed[O]` is not resolved yet: `xpos` stops
   at it, and `xahead` reads the WAL further until `confirmed[O]` reaches `l`
   or a rolled back interval containing this row appears.
4. An asynchronous row is sent: `xpos` reaches it only when all the previous
   synchronous rows are resolved, and the rows that waited for a rolled back
   transaction belong to its rolled back interval.
5. The synchro rows and the transactions skipped by rule 1 are sent as NOPs,
   row by row, like the rows of local spaces now, so the subscriber's vclock
   follows `xpos`. The `WAIT_SYNC` and `WAIT_ACK` flags are cleared in the sent
   transactions: for the subscriber they are already confirmed.

Rules 1 and 2 together: a row is confirmed when `l <= confirmed[O]` and no
known rolled back interval contains it. It holds because of two facts:

- A row is never rolled back after its confirmation: confirmed rows leave the
  queue, and a rollback starts from the first synchronous row still in it.
  For a PROMOTE this is also the poisoning by the confirmed vclock: a PROMOTE
  is rejected instead of applied if the limbo has confirmed rows beyond its
  confirmed vclock (see [pending PROMOTE](#pending-promote)). So no later
  interval contains a confirmed row, and `xpos` can send it.

  > The border can still be below a confirmed LSN. Node 2 writes a pending
  > PROMOTE `2:1` with border 1, but owner 1 confirms its sync `1:2` by
  > `1:3` before it learns about term 2. Then node 1 wins term 3 and chains
  > its PROMOTE `1:4` over `2:1`: it inherits border 1, and its
  > `vclock[1] = 4` names its own row, so it is not poisoned. Its CONFIRM
  > rolls back from LSN 2 only `1:5`, still in the queue, and `1:2` stays
  > confirmed. `xpos` has sent `1:2` before the interval is known: `1:3`
  > resolves all the rows before it, so `xahead` stops there
  > (`test_border_below_confirmed()`).
- A confirmation can name an LSN above the rows rolled back before it: a
  CONFIRM after a ROLLBACK, or the confirmed vclock of an applied PROMOTE
  naming the PROMOTE row of the previous owner. Their interval is already
  known then, so rule 1 goes first.

`xahead` works only while `xpos` stands at an unresolved row, and stops as soon
as the row is resolved. So when catching up on old xlog files, where
everything is already resolved, it reads only up to the nearest resolving row,
and when reading the end of the WAL it is ahead of `xpos` by no more than the
limbo size (`replication.synchro_queue_max_size`), and the repeated reading of
headers usually hits the page cache. The relay state is one vclock, the
applied term, the segment owner, at most one rolled back interval (several
only after [quorum timeouts](#without-the-timeout-rollback)) with the end of
the skipped rows, and the pending PROMOTEs, which exist only during an owner
change. The holds of the GC consumer add at most the rolled back rows and
PROMOTEs the subscriber has not acknowledged yet.

The relay relies only on the WAL of its instance: a transaction is sent when the
resolving row is written to the WAL of the source itself. So the source can be
any instance of the replicaset, including a replica: a confirmed transaction is
present on a quorum and on any future limbo owner and cannot be rolled back, and
an unconfirmed one is not sent by the source. The parsing depends only on the
WAL contents, so after a reconnect or a restart of the source the relay gets the
same result (see [reconnect](#reconnect)).

If an unresolved row has reached the end of the WAL, the relay waits for new
rows, sending heartbeats meanwhile. The delivery delay is the time of the
transaction confirmation plus the time of delivering the resolving row to the
source (zero for the limbo owner). On an owner change the rows of the previous
owner that are not confirmed yet wait for the CONFIRM of the PROMOTE, that is
one more quorum round.

### Without the timeout rollback

The ROLLBACK rows are to be removed together with the rollback on a quorum
timeout. Then the relay becomes simpler:

- The rows are rolled back only by the ownership changes, each of which ends
  the segment of `xpos`. So there is at most one rolled back interval instead
  of a list.
- No synchronous row stays unresolved while the rows after it are resolved:
  the CONFIRMs resolve prefixes of the queue, and the end of the segment
  resolves the rest. So the GC consumer holds at most one rolled back row: the
  first rolled back row of the segment, until the subscriber acknowledges its
  end.
- The model loses the ROLLBACK row, its branches in `Relay` and
  `limbo_replay()`, and the examples with it.

The relay still has to handle the ROLLBACK rows in the xlog files written
before the removal, so the general algorithm stays until such files can no
longer be read.

### Retaining xlog files

The acknowledged vclock V covers the rows `xpos` passed before it, sent or
skipped: the skipped rows are sent as NOPs. So the GC consumer of the
subscriber advances by V, as now, but is set not to V itself. It is set to
`subscriber_spos`: the start position S a restart from V would read from (see
[reconnect](#reconnect), `Relay.subscriber_spos()` in the model). The xlog
files are kept from `subscriber_spos`.

V alone is not enough for a restart: the relay must see the PROMOTEs that were
pending at V, to apply them by their CONFIRMs after V, and the synchronous
transactions the subscriber received before V whose rollback comes after V.
`subscriber_spos` is the oldest of these rows, or V if there are none. The
rows pending at it are taken into account too, see [reconnect](#reconnect).

### Reconnect

After a reconnect or a restart of the source the relay has no state. For the
subscriber's vclock V it finds the start position S
(`Relay.subscriber_spos()` in the model). S starts at V and moves back to the
oldest row pending at S, that is, written before S and resolved at S or after:

- a rolled back synchronous transaction: the transactions after it can be
  queued behind it and rolled back together with it, and `xpos` must see it to
  wait for the rollback. A confirmed synchronous transaction does not hold S:
  the asynchronous transactions queued behind it are committed with it, and
  rule 4 sends them;

  > Owner 1 writes the sync `1:1`, confirms it by `1:2`, then writes the sync
  > `1:3` and the async `1:4`, queued behind it. The quorum timeout of `1:3`
  > rolls back both by the ROLLBACK `1:5`. The subscriber has received `1:3`
  > as a NOP, so V = `{1: 3}`. Starting from V, `xpos` would meet the async
  > `1:4` with all the known synchronous rows resolved and send it by rule 4.
  > S is `{1: 2}` instead: `xpos` meets `1:3` again, waits for `1:5` and skips
  > `1:4` by rule 1 (`test_restart_behind_rollback()`). If `1:5` were a
  > CONFIRM of `1:3`, `1:4` would be committed, and starting from V would be
  > right.

- a PROMOTE, resolved when applied, replaced or dropped: a restart must see it
  to apply it.

  > Owner 1 writes the sync `1:4` and confirms it by `1:5`. Node 2 writes a
  > pending PROMOTE `2:1` with border 4, and owner 1 writes the sync `1:6` and
  > `1:7`. The CONFIRM `2:2` applies the PROMOTE and rolls back `1:6` and
  > `1:7`. The subscriber has received `2:1` and `1:6` as NOPs, so
  > V = `{1: 6, 2: 1}`. Starting from V, `xahead` would not know the PROMOTE,
  > would take `2:2` for a CONFIRM of transactions of node 2, and `xpos` would
  > wait at `1:7` forever. S is `{1: 5}` instead, the vclock just before
  > `2:1`: `xahead` reads the PROMOTE, and `2:2` applies it
  > (`test_restart_during_promote()`).

This repeats: an older row can be pending at the new S (`test_delayed_ack()`).

Both cursors start at S with an empty state. `xpos` handles the rows covered by
V as usual, to rebuild the state, but does not send them. The empty state is
enough:

- No row pending at S lies before it: no PROMOTE, and no rolled back
  interval that starts before S ends at S or after.
- The confirmations before S resolve only the rows before it.
- `xahead` learns the segment owner from the first synchronous row after S.
  If an ownership change is applied before any, the owner is unknown, and no
  interval is added. No row after S needs one: the rolled back synchronous
  rows before S hold S, so a rolled back row is always seen, and the
  asynchronous rows queued behind the confirmed ones are committed.
- The relay does not know the confirmations before S and can keep a PROMOTE
  poisoned by them. It is safe: such a PROMOTE is never confirmed and only
  holds the xlog files until it is dropped.

V alone does not tell where S is: a PROMOTE can stay pending for any number
of xlog files, as asynchronous transactions are written meanwhile.
The relay finds S in one of the ways:

1. The GC consumer of the subscriber. Its vclock is `subscriber_spos`, that
   is, S for its latest acknowledged vclock, and S for any greater V is not
   before it. This is the base way. A source without the consumer of the
   subscriber (for example, an anonymous replica switched to another source),
   or with a consumer above V, rejects the subscription, and the subscriber
   has to rejoin. The join creates the consumer at the position of its read
   view, not passing the pending PROMOTEs of the limbo at that moment: the
   read view has no unconfirmed transactions (`txn_checkpoint_build()` waits
   for them).
2. A scan of all the kept xlog files. The relay starts from the oldest
   snapshot, which has no unconfirmed transactions and keeps the pending
   PROMOTEs, and reads the xlog files after it up to V without sending
   anything. It needs no consumer, but reads all the kept WAL on each
   subscription. The source can cache the state at the beginning of each
   xlog file: the pending PROMOTEs and the first unresolved synchronous
   transaction. It is the state at the beginning of the previous file
   updated by its rows, so the scan is done once. A subscription starts from
   the file of V, or from the first unresolved transaction of its state, if
   it is earlier: `xpos` must see it if it is rolled back.
3. The state in the xlog header. When the source opens a new xlog file, it
   writes the same state into its header, and the relay starts from the file
   of V with it, the same way. It needs no consumer and no scan, but changes
   the xlog format. The limbo runs in the TX thread and the files are rotated
   in the WAL thread, so the header must also include the rows that are
   written but not yet processed by the limbo.

If the needed files are already removed, the subscription fails as on any
missing xlog file, and the subscriber tries another source.

### Alternative: the applied border in the CONFIRM

The pending PROMOTEs are the most complex part of the relay: it keeps them,
tracks their poisoning, and the restart has to find them before V. All of it
is needed only because the CONFIRM applying a PROMOTE names just its LSN, and
its effect depends on the state before it. One change makes the row enough
for the relay: the instance writing a row applying an ownership change to its
own WAL, a CONFIRM applying a PROMOTE or an immediately applied PROMOTE or
DEMOTE, adds to it the owner it rolls back and the border, as applied in this
WAL. The limbo computes them when it checks the row before the write (for
example, `txn_limbo_filter_promote_pre_commit()` for a CONFIRM), whether the
row is its own or received by the applier. The other rows stay as they are,
and the limbos downstream still apply the PROMOTE by its pending row, as now.

The values have to be filled by the writing instance, not by the author of
the CONFIRM: the border depends on the ownership change applied before, and
the instances can apply the CONFIRMs of different origins in a different
order:

> In `test_delayed_ack()` node 3 can write its CONFIRM `3:2` before it
> receives the CONFIRM `2:2` of node 2. In the WAL of node 3 the owner is
> still 1, and the PROMOTE of node 3, built against owner 1, rolls back owner
> 1 from LSN 6. In the WAL of the source `2:2` comes first, node 2 becomes the
> owner and writes the sync `2:3`, and `3:2` rolls back owner 2 from LSN 1.

For the same reason, whether a CONFIRM applies a PROMOTE is known only to the
writing instance. A late CONFIRM of a covered PROMOTE is written by its
author, who does not know that the PROMOTE is covered, and is a no-op where
the chain was applied first. If the relay recognized the applying CONFIRMs by
the data of the author, it would have to maintain the applied term to skip
such a CONFIRM, and to store the term together with S for a restart, as the
empty state at S does not know it:

> The WAL of node 1. Node 3 writes a pending PROMOTE `3:1` in term 2. Node 1
> is elected in term 4 and chains its PROMOTE `1:1` over `3:1`, and its
> CONFIRM `1:2` applies both. Owner 1 writes the sync `1:3`. Then the late
> CONFIRM `3:2` of the covered `3:1` arrives: node 3 wrote it before it
> received `1:2`, and node 1 accepts it as a no-op
> (`txn_limbo_filter_confirm()`). `1:4` confirms `1:3`. A relay that knows
> term 4 skips `3:2` and sends `1:3`. A relay restarted from S
> `{1: 2, 3: 1}` has not seen `1:2` and does not know term 4: it would take
> `3:2` for a CONFIRM applying `3:1`, which was built against owner 1 with
> border 0, and would skip the committed `1:3` as rolled back.
>
> With the change node 1 writes `3:2` without the owner and the border, and
> the relay takes it for a plain CONFIRM of origin 3 up to LSN 1. It confirms
> nothing unresolved: node 3 has no unresolved synchronous rows up to its
> PROMOTE row. Node 3 writes `3:2` with them, as it applies `3:1` there.

Then the relay state is `confirmed`, the rolled back intervals, the end of
the skipped rows and the rollback holds:

- The relay does not keep the pending PROMOTEs and does not track their
  poisoning: a pending PROMOTE row is a no-op, and a row with the owner and
  the border tells the relay to confirm the owner up to the border and to
  roll back the rest.
- The relay does not maintain the segment owner and the term.
- The GC consumer holds only the rolled back synchronous rows, and S is found
  in one step: V, or the oldest rolled back synchronous transaction received
  before V whose rollback comes after V. The start state of a restart is S
  alone.

The costs:

- The rows applying an ownership change get the owner and the border filled
  by the instance writing them to its WAL, so the same row has different
  bodies on different instances. The synchronous PROMOTE is not released
  yet, so the format can still be changed.
- The xlog files written before the change have the rows applying an
  ownership change without the owner and the border. Most likely the
  subscription of this type will be refused until a snapshot is made on the
  new version. The exact rule is to be decided together with the change.

### Relay model

[subscribe_confirmed_relay.py](subscribe_confirmed_relay.py) is a simplified
model of the relay: the WAL is a list of rows, and the relay returns the rows
it would send to the subscriber. A row stands for a whole transaction. It has
no xlog files, no waiting for new rows, no NOPs, and no clearing of the
`WAIT_SYNC` and `WAIT_ACK` flags. The examples at the end of the file are
checked with assertions on run (`python3 subscribe_confirmed_relay.py`):

- against the expected rows;
- against `limbo_replay()`: an independent replay of the WAL on a model of the
  limbo queue, which also checks that the examples follow the rules of the
  segments;
- with a restart after the subscriber has received each prefix of the WAL
  (`check_restarts()`): the restart starts from `Relay.subscriber_spos()`
  with an empty state and must send the rest of the rows of the full run. The
  start position is also taken for each shorter prefix, as if the latest
  acknowledgements were lost.

`test_random()` runs the same checks on random WALs which `limbo_replay()`
accepts.

## Consequences for the subscriber

- The WAL of the subscriber has NOPs in place of the synchro rows of the
  source and of the rolled back transactions. So an anonymous replica that
  received the journal with this type cannot continue working as a regular
  replica (for example, after `replication.anon = false`) without a rejoin:
  its limbo does not know the owner and the term of the source.
- With the GC consumer way of [reconnect](#reconnect), an anonymous replica
  cannot switch to a source that has no GC consumer for it without a rejoin.
- Reads on the subscriber never see transactions that will be rolled back
  later, but lag behind the source by the confirmation time.
- The type naturally combines with the anonymous subscription
  (`IPROTO_REPLICA_ANON = true`): both modes are meant for subscribers outside
  the quorum.
