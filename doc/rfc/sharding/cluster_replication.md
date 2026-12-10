# Cluster replication

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

The document describes spaces whose metadata is distributed through the
cluster replication group. One kind of cluster spaces, global spaces, is
described in detail. Another kind, sharded spaces, is described only at a high
level.

The cluster gets the ability to replicate transactions from a dedicated
replicaset, the chancellery, to the other replicasets of the cluster.
Semantically it is a single writer - multiple readers mode: changes are written
only to the chancellery and are asynchronously distributed to the other
replicasets of the cluster, while the data on the chancellery is stored
reliably thanks to synchronous replication. On the other synchronous
replicasets of the cluster a linearizable read of a global space is possible by
reading the linearization point on the chancellery and waiting until the
transaction is applied on the replicaset. Garbage collection follows the low
watermark principle: the WAL replication queue can be removed up to the
confirmation point of the most lagging replicaset, but not longer than a TTL
for a replicaset that does not progress. Global spaces can be used to store
cluster-wide metainformation of an application (for example, SQL view
definitions or metadata for export to external systems).

![The chancellery and the replicaset masters pulling the cluster journal from
its instances](cluster_architecture.svg)

A possible implementation is proposed: mark some transactions written to the
WAL of the chancellery as cluster ones and replicate them to the other
replicasets. Only a synchronous (Raft-based) commit of cluster journal
transactions (metadata of cluster spaces and data of global spaces) in the
chancellery is considered.

## Prior work

There is an earlier proposal on the same topic, Clusterwide replication
(2023). It is not available in the repository.

Common parts:

- One replicaset (the chancellery) is used to write cluster journal
  transactions, and all the other replicasets receive the changes
  asynchronously. This replicaset must use synchronous replication.
- Cluster replication breaks in a replicaset where a cluster journal
  transaction cannot be applied for some reason. The transaction is not rolled
  back, and its success depends only on the state of the chancellery.
- A position in the cluster journal is stored: a cluster row has two positions
  (its own `replica_id : lsn` and the position in the cluster journal).
- Joining a replicaset: a snapshot of the cluster state is turned into INSERT,
  REPLACE and DELETE in the WAL of the replicaset, as in the rebootstrap of the
  earlier proposal (see [joining a replicaset](#joining-a-replicaset)).
- A registry of the cluster replicasets, an analogue of `_cluster` from the
  earlier proposal (here it is the global space `_cluster_replicasets`, so as
  not to rename the existing `_cluster`, see [replicaset
  registry](#replicaset-registry)).
- The source of cluster journal transactions: the priority of the chancellery
  instances is set manually, for example so that instances from the same data
  center go first (see [choosing the cluster journal
  source](#choosing-the-cluster-journal-source)).

Differences:

- *Chancellor* here means the chancellery master, while in the earlier
  proposal it denotes the whole replicaset.
- System spaces. The earlier proposal makes the system spaces (`_space`,
  `_index`, `_func`, `_user`, `_priv`) global when the cluster is bootstrapped
  with a chancellery (otherwise nothing changes, and they remain replicaset
  spaces). This document keeps the system spaces as replicaset spaces, so it is
  still possible to create per-replicaset objects in a multi-replicaset
  cluster.
- Instead of fighting anomalies of applying cluster journal transactions in
  asynchronous replicasets, it is proposed to accept them. The anomalies are
  described, and to fix them it is possible to detach from the cluster
  replication and resolve the conflicts manually. This approach was suggested
  in the comments to the earlier proposal.

Additionally described:

- The cluster configuration. The earlier proposal does not describe it, since
  it was written before the cluster config appeared. This document is written
  after the cluster config and describes some new options of it.
- Dynamic choice of the cluster journal source as an idea for the next stages
  (see [ideas for the next stages](#ideas-for-the-next-stages)): it covers a
  slightly wider scope of use cases (for example, a replica was moved from one
  data center to another, and the priority list was not updated manually), but
  may be an excessive complication.

## Decisions

- [x] Whether to use separate system spaces for cluster objects in replicasets
  (see [separate namespace for cluster
  spaces](#separate-namespace-for-cluster-spaces)).\
  Decision: no. Metadata of cluster spaces is stored in the same system spaces
  as metadata of replicaset spaces, and a name clash of a cluster space with a
  replicaset space breaks cluster replication on that replicaset, like a name
  clash in regular replication (see restriction (3) in
  [restrictions](#restrictions)).
- [x] Whether identifiers of cluster objects are the same on all replicasets.
  The alternative: each replicaset allocates an identifier itself, and cluster
  journal transactions are patched on apply (see [different cluster space
  identifiers on
  replicasets](#different-cluster-space-identifiers-on-replicasets)). The
  alternative does not require a separate range and simplifies turning
  existing spaces into cluster ones, but the identifier of a cluster space is
  no longer the same in the cluster: a client or a router accessing the space
  by identifier must know the identifier on each replicaset, and the applier
  has to patch some identifiers in transactions so that they refer to the
  right objects in the replicaset.\
  Decision: identifiers of cluster objects are the same on all replicasets
  (see [identifiers](#identifiers)). Patching identifiers in the alternative
  is ad hoc and fragile: if some identifier is not patched (for example, in a
  new system space or a new option), the transaction is applied on the
  replicaset but refers to a wrong object, and the cluster ends up in an
  invalid state that is hard to detect and fix.
- [x] The chancellery replicaset cannot be changed in the first
  implementation (see restriction (2) in [restrictions of the initial
  implementation](#restrictions-of-the-initial-implementation)).

## Cluster spaces

Here and below a space is a regular Tarantool space (`space_type =
SPACE_TYPE_NORMAL`, `group_id = GROUP_DEFAULT`), which is created when these
options are omitted. Local and temporary spaces are not considered, and their
behaviour is not affected.

A cluster space is a space whose metadata is replicated to all nodes of the
cluster. In a cluster with several replicasets the metadata of a cluster space
is synchronized between all nodes of the cluster and is readable on each of
them.

The document considers the following kinds of cluster spaces:

1. Cluster replicated (or *global*) spaces: spaces whose data is replicated
   between all nodes of the cluster.
2. Sharded spaces. Logically a sharded space is a union of copies of the space
   on all replicasets (shards), and a write to a shard is a replicaset
   transaction. So sharded spaces are very close to spaces sharded with
   vshard, with the difference that the Tarantool core explicitly knows that
   they are sharded and is responsible for their API and for working with
   buckets (ranges). This document describes only the distribution of their
   metadata; the sharding semantics is out of its scope.

Why are cluster spaces needed?

**System global spaces are needed**:

- To distribute system cluster objects:
  - `box.space._cluster_schema` -- the cluster parameters, including the
    chancellery (see [storing the chancellery](#storing-the-chancellery)).
  - `box.space._cluster_replicasets` -- the registry of the cluster
    replicasets (see [replicaset registry](#replicaset-registry)).

**User global spaces are needed**:

- To distribute metainformation over the cluster in products built on top of
  Tarantool. For example, this way a product can consistently distribute
  custom cluster objects that are not a part of the Tarantool core, such as
  cluster views. For that it creates a global space `views`, writes the
  logical plans of the views to it, and updates its in-memory state from an
  `on_commit` trigger of this space that is executed on each node of the
  cluster when a cluster journal transaction is applied (a *global
  trigger*).
- To distribute small tables (dictionaries) over the cluster.

**Sharded spaces are needed**:

- For distributed storage of space data and parallel processing. There are
  several products for Tarantool providing sharded spaces. The motivation for
  supporting sharding in the Tarantool core is given in the [root
  document](13888-builtin-sharding.md#background-and-motivation).

### Restrictions

Restrictions that we assume we will **never** want to lift. They are
described to simplify the implementation of the proposed entities.

1. Cluster objects (metadata of cluster objects and data of global spaces) are
   changed by a synchronous transaction of the chancellery: a cluster journal
   transaction is committed by the chancellery quorum, and an asynchronous
   commit will never be needed for it. On the other replicasets it is applied
   in the replication mode of the replicaset (see [replicaset replication
   mode](#replicaset-replication-mode)).
2. Cluster objects are changed only by one node of the cluster, called the
   *chancellor*. The chancellor is the current master of the *chancellery*, a
   replicaset fixed in the cluster configuration (see
   [chancellor](#chancellor)). The exception is a manual state repair on a
   replicaset master detached from the chancellery (see [manual state repair:
   detaching from the
   chancellery](#manual-state-repair-detaching-from-the-chancellery)): such
   changes are not cluster journal transactions and affect only that
   replicaset.
3. The success of a cluster journal transaction does not guarantee that it will
   eventually be applied on all replicasets in the absence of system problems
   (lack of memory, broken disks and so on). It is possible that such a
   transaction is applied by the chancellor, but leads to a replication failure
   on one of the replicasets due to, for example, a space name clash.\
   In the first implementation it is proposed to do pre-checks instead of
   providing a guarantee (for example, to visit the replicasets and check that
   there is no space with such a name): this should simplify the implementation,
   because no 2PC is needed then, and it covers most use cases. The guarantees
   may be added in the future, when (if) 2PC appears.

### Restrictions of the initial implementation

Several restrictions that are **proposed** not to be implemented in the
**initial version**, but which, in our opinion, will not require reworking the
base of the implementation if we decide to implement them in the future:

1. Cluster sequences; functional indexes, custom collations and foreign keys
   in cluster spaces.
2. Changing the chancellery. The chancellery is set on the cluster
   initialization and cannot be changed (see [chancellor](#chancellor)): there
   is no clear reason to allow changing it in the first implementation, and
   the implementation can assume it does not change. If it needs to be
   changed, this can be designed separately. The chancellor (the chancellery
   master) changes as a regular replicaset master change.
3. Other failover modes for the chancellery. In the first implementation the
   chancellery uses only `replication.failover = 'election'` (see
   [chancellor](#chancellor)). The other modes, including `'supervised'`, can
   be allowed later, if it is shown for them that the old and the new
   chancellor cannot commit different transactions with the same CSN.

### Cluster journal transactions

A *cluster journal transaction* is a transaction that:

- Is written to the chancellery (executed by the chancellor).
- Gets a CSN when it is committed in the chancellery (see [maintaining the
  cluster journal](#maintaining-the-cluster-journal)).
- Does not wait for the other replicasets: they receive an already committed
  transaction and apply it asynchronously.

A consequence of restriction (3): the success of such a transaction (whether
the chancellor commits it) depends only on the state available on the
chancellor, so it does not need a distributed PREPARE phase, and the applied
operations are the same for all replicasets (unlike transactions over sharded
spaces).

Cluster journal transactions are used for:

- Transactions over metadata of cluster objects (spaces, users, roles,
  grants, functions).
- Writes to global spaces.

### API

Cluster spaces (both global and sharded) and replicaset spaces are in the same
namespace. In Lua cluster spaces are created via `box.schema` and are
available via `box.space` and `box.schema`.

```lua
local s = box.schema.space.create('t', {if_not_exists = true, type = 'global'})
s:create_index('pri')
box.space.t:insert{1, 2, 3}
box.space.t:get{1}
```

> Note: the `is_global` / `is_sharded` flags for a space are not supported,
> since `type` was introduced exactly to replace flags that cannot be set
> simultaneously, which is the case for these flags.

For a sharded space `box.space.<name>` on each replicaset is its local part
(shard) on this replicaset. Identifiers of cluster spaces are allocated from a
separate range and *typically* do not intersect with identifiers of replicaset
spaces, but they can intersect if a user explicitly allocated a wrong
identifier inside a replicaset. In this case, as in the case of a name clash
of a local space with a global one, cluster replication fails on the
replicaset where the clash happened (see restriction (3) in
[restrictions](#restrictions)).

Access to cluster spaces by identifier works through the existing IPROTO
without changes.

### DDL, options and engines

Cluster spaces support the same DDL as regular spaces: creating, altering
(`alter`, `format`, `rename`), `truncate` and dropping a space, as well as
creating, altering and dropping indexes. The only difference is that the DDL
is a cluster journal transaction. The DDL and options specific to global
spaces are described in [DDL](#ddl).

The options `is_local`, `temporary` and `type = 'data-temporary'` are
forbidden for all cluster spaces: the data of both global spaces and shards
must survive a restart and be replicated (over the cluster or inside the
replicaset respectively).

### Configuration

The chancellery is set in the cluster configuration in the `cluster` section
on the replicaset level:

```yaml
groups:
  group-001:
    replicasets:
      replicaset-002:
        cluster:
          is_chancellery: true         # this replicaset is the chancellery
```

`cluster.is_chancellery` fixes the replicaset as the chancellery (see
[chancellor](#chancellor)). At most one replicaset of the cluster can have
`is_chancellery: true`; without it the cluster has no cluster journal. The value
cannot be changed after the cluster initialization (see [storing the
chancellery](#storing-the-chancellery)).

The `cluster.sources` option sets the priority of the chancellery instances
from which the replicaset master receives the cluster journal (see [choosing
the cluster journal source](#choosing-the-cluster-journal-source)). It can be
set on any level of the configuration, for example on the instance level, so
that the master in each data center prefers the chancellery instances from the
same data center:

```yaml
groups:
  group-002:
    replicasets:
      replicaset-003:
        instances:
          instance-005:
            cluster:
              sources: [instance-004, instance-003] # same DC first
```

The `cluster.gc_consumer_ttl` option (3600 seconds by default, similar to
`replication.anon_ttl`) sets how long the chancellery instances retain xlog
files for a replicaset that lags and does not progress (see [delivery and
catch-up](#delivery-and-catch-up)). The option is set on the chancellery
level.

> A configuration where `cluster.sources` contains an instance that is not a
> part of the chancellery (for example, due to a typo or after the instance
> was moved to another replicaset) is rejected, as well as a configuration
> that contradicts the stored `cluster.is_chancellery` value: otherwise the
> master would silently connect to any instance, and the configured priority
> would be lost.

The chancellery must use synchronous replication (`replication.mode =
'sync'`), and it is recommended for the other replicasets (see [replicaset
replication mode](#replicaset-replication-mode)). Besides, the chancellery must
use Raft elections (`replication.failover = 'election'`) with a quorum of at
least a majority of its instances, and a configuration where this is not so is
rejected (see [chancellor](#chancellor)).

There is no separate cluster quorum: a cluster journal transaction is
committed by the chancellery quorum (`replication.synchro_quorum` of this
replicaset). So the durability of cluster journal transactions is determined
by the chancellery, and its replicas are recommended to be placed in several
physical locations (see [maintaining the cluster
journal](#maintaining-the-cluster-journal)).

### Ordering with writes to shards

A sharded space on each replicaset has a local part (shard), to which
replicaset transactions can write.

The local part is stored in `_space` of the replicaset: it is
`box.space.<name>` on this replicaset (see [API](#api)).

For example, the following scenario is possible:

- A sharded space t is created on the chancellor by a cluster journal
  transaction. After the commit it is delivered to the replicaset rs1, and its
  master writes it to the WAL of rs1 as the transaction T0 (see [writing a
  cluster journal transaction](#writing-a-cluster-journal-transaction)).
- On the replicaset rs1 a replicaset transaction T1 is executed, writing data
  to the shard of this space. Besides, this transaction can write to replicaset
  spaces and sequences.
  > Example: a product built on top of Tarantool implements its own way of
  > inserting sharded data, independent of the Tarantool core.

So T0 and T1 must be explicitly ordered: all replicas of the replicaset must
apply them in the same order, including after a replicaset master change. This
is guaranteed only in replicasets with synchronous replication. For
asynchronous replication the document only describes some possible artifacts
and introduces a separate mode to fix them manually (see [replicaset
replication mode](#replicaset-replication-mode)).

### Users and privileges

Cluster users, roles and grants are cluster objects: they are created on the
chancellor and distributed by the cluster journal like cluster spaces. Their
identifiers are described below; their configuration and the privilege model are
out of scope of this document.

## Cluster replicated (global) spaces

A cluster replicated space is a space whose data (tuples) is replicated to all
nodes of the cluster. In this document such spaces are called *global*
spaces.

Global spaces support the same features as regular spaces: each node
maintains indexes of global spaces, whose contents are kept in sync by the
cluster journal (see [maintaining the cluster
journal](#maintaining-the-cluster-journal)).

### DDL

Global spaces support all DDL of cluster spaces (see [DDL, options and
engines](#ddl-options-and-engines)), including DDL that checks the existing
tuples (for example, creating a unique index or narrowing a field type): if
the data of global spaces has diverged (for example, because of a user
trigger), this may lead to replication failures on the corresponding
replicaset, see restriction (3) in [restrictions](#restrictions).

Synchronicity of a global space is not set by an option: a write to it on the
chancellery is always synchronous (see restriction (1) in
[restrictions](#restrictions)), and on the other replicasets a cluster journal
transaction is applied in the replication mode of the replicaset (see
[replicaset replication mode](#replicaset-replication-mode)). The `is_sync`
option for global spaces is rejected with `compat.box_cfg_replication_mode =
'new'`, and with `'old'` the chancellor forcibly writes a cluster journal
transaction as synchronous regardless of the space options, while the option
affects only the properties of the space on replicasets other than the
chancellery.

All engines are supported: their data structures do not depend on whether the
space is global.

> Transactions with global spaces inherit the restrictions of transactions with
> spaces of the corresponding engine. For example, a `linearizable` read
> requires MVCC to be enabled.

### Mixing cluster and replicaset objects

One more restriction that we do not plan to lift: a transaction can write
either only to cluster objects or only to replicaset ones, that is, cluster
journal transactions are not mixed with replicaset ones. Cluster objects here
are global spaces and metadata of cluster objects (spaces, users, roles,
grants, functions). Replicaset objects are replicaset spaces and sequences, as
well as shards of sharded spaces: a transaction can write to a shard together
with replicaset spaces and sequences (see the transaction T1 in [ordering with
writes to shards](#ordering-with-writes-to-shards)), but not together with
global spaces.

Currently we see no use for cross transactions, and implementing them later
would require the ability to split a transaction into its cluster and local
parts: for example, on restart a node must apply the cluster journal
transactions it missed while it was disconnected, so a transaction writing
both to a global space and to a regular space would have to be split in two.

The restriction does not apply to changes on a master detached from the
chancellery: they are replicaset transactions and can write both to cluster
objects and to replicaset objects.

### Waiting for commit

A write to a global space and DDL of cluster spaces wait for the commit in the
same way as synchronous replicaset transactions, with the same options and the
same semantics: the cluster commit is the confirmation of the transaction in
the chancellery (see [writing a cluster journal
transaction](#writing-a-cluster-journal-transaction)). The client does not
wait for the delivery of the transaction to the other replicasets.

- A client on the chancellor waits for the cluster commit no longer than
  `txn_synchro_timeout`. If the transaction is not committed within this time,
  the client gets the `ER_SYNC_TIMEOUT` error, and the transaction is not
  rolled back: it keeps waiting and can be committed later.
- A write to a global space or DDL on a node that is not the chancellor fails
  with `ER_READONLY` (similar to a write to a space on a read-only node). The
  exception is a replicaset master detached from the chancellery (see [manual
  state repair: detaching from the
  chancellery](#manual-state-repair-detaching-from-the-chancellery)): there
  such changes are executed as replicaset transactions without waiting for the
  cluster commit.

### Reading global spaces

Reads of global spaces are local: they are executed on the node that received
the request, without contacting the chancellor. So a node other than the
chancellor can see global spaces with a lag, and there is no read-your-writes
guarantee between different nodes.

In each replicaset a cluster journal transaction is a regular transaction of
this replicaset (see [writing a cluster journal
transaction](#writing-a-cluster-journal-transaction)), so the isolation levels
work for global spaces the same way as for regular spaces. A replicaset with
synchronous replication is described below: in an asynchronous replicaset a
cluster journal transaction, like any asynchronous one, is considered
confirmed right after it is written to the WAL (see [replicaset replication
mode](#replicaset-replication-mode)).

- `read-committed` sees a cluster journal transaction as soon as it is written
  to the WAL of the node. On the chancellery this can be a not yet committed
  transaction that will be rolled back later (for example, on a chancellor
  change). Only committed transactions are delivered to the other replicasets;
  such a transaction can be rolled back only on a master change of its
  replicaset, and then it will be delivered again.

- `read-confirmed` sees a cluster journal transaction only after CONFIRM in
  the replicaset of the node, that is, only transactions committed in the
  cluster journal.

- `best-effort` (the default level) works the same way as for regular spaces:
  a read-only transaction (including an autocommit select) sees a cluster
  journal transaction as `read-confirmed`, and a transaction that has already
  written something sees it as `read-committed`. Without MVCC reads always
  work as `read-committed`.

- `linearizable` guarantees that a read sees all cluster journal transactions
  committed before the transaction start, on any node of the cluster:

  ```lua
  box.begin({txn_isolation = 'linearizable'})
  local tuple = box.space.t:get{1}
  box.commit()
  ```

  As for regular spaces, the node finds a linearization point and waits until
  it applies the cluster journal up to it. Since the commit of a cluster
  journal transaction is its confirmation in the chancellery (see [maintaining
  the cluster journal](#maintaining-the-cluster-journal)), it is enough to get
  the linearization point only from the chancellery, without contacting the
  other replicasets. For that the existing mechanism of `linearizable` reads
  inside a replicaset is used (`box_wait_linearization_point()`): a
  chancellery instance collects vclocks from as many chancellery nodes as
  intersect with any of its quorums, waits until it receives the rows up to
  this vclock, and waits until the last transaction in its limbo is resolved
  (confirmed or rolled back). After that the linearization point is the last
  confirmed CSN of this instance.

  > Waiting for the limbo resolution is needed, since a written but rolled
  > back CSN may never appear in the cluster journal again (another
  > transaction or none may get it), and waiting for it to be applied could
  > last forever.

  A chancellery node executes this procedure itself. A node of another
  replicaset does not connect to the chancellery: the linearization point for
  it is requested by the master of its replicaset, which is connected to the
  chancellery anyway through its cluster journal source.

  1. A replica (or the master itself) sends a request to the master of its
     replicaset after the transaction starts.
  2. The master forwards the request to its source. The source executes the
     procedure and returns the linearization point, and the master passes it
     to the replica.
  3. The replica waits until its confirmed CSN reaches the linearization
     point: the cluster journal comes to it through the master of its
     replicaset.

  No separate request type or connection is needed for that. Inside a replicaset
  `box_wait_linearization_point()` already uses the replication streams: the
  relay sends an incremented `vclock_sync` in a heartbeat, the applier of the
  peer returns it in an ack together with its vclock, and this way the node
  learns the state of its peers. Here the same mechanism works in the opposite
  direction, from the subscriber to the source: the subscriber (a replicaset
  master subscribed to its cluster journal source, or a replica subscribed to
  the master of its replicaset) passes an incremented `linearization_sync` in an
  ack, the relay on the other side sees the new value and requests the
  linearization point (on the source by executing the procedure above in the TX
  thread, on the master by forwarding the request to its source), and then sends
  the same `linearization_sync` together with the linearization point in a
  heartbeat. Only two new fields are needed: in the ack and in the heartbeat.

  The linearization point is computed by a chancellery instance after the
  transaction starts, so it covers all cluster journal transactions committed
  before its start, regardless of the node the request goes through. The
  master cannot answer with a CSN it already knows (for example,
  `committed_csn` received from the source): the source can lag or be cut off
  from the chancellor (see [choosing the cluster journal
  source](#choosing-the-cluster-journal-source)), so the procedure is executed
  anew for each request. The master can serve several waiting transactions
  with one request to the source, but only those started before this request
  was sent; transactions that came later wait for the next request, to
  guarantee correctness of the linearization point.

  So only replicaset masters connect to the chancellery, and replicas need
  neither the list of chancellery instances nor privileges on it. The cost is
  an additional network hop (replica -> master -> source) and a round trip
  inside the chancellery per transaction. If the replicaset master is unknown
  (a master change is in progress), the master has no source, or the
  chancellery is unavailable, a `linearizable` transaction fails by timeout,
  while reads on the other isolation levels keep working.

  The restrictions of `linearizable` are the same as for regular spaces
  (memtx, MVCC enabled). In asynchronous replicasets `linearizable`
  transactions with global spaces are rejected, as well as transactions with
  replicaset spaces: the RFC on replication modes forbids `linearizable` for
  replicated spaces in the `'async'` mode (see [replicaset replication
  mode](#replicaset-replication-mode)). Besides, a `linearizable` transaction
  reads either only global spaces or only replicaset spaces: otherwise it
  would need two linearization points.

## Implementation

Cluster system spaces are created on each instance on bootstrap together with
the other system spaces:

- `box.space._cluster_schema` -- a global system space with the cluster
  parameters (see [storing the chancellery](#storing-the-chancellery)). Its
  identifier is taken from the system space range (see
  [identifiers](#identifiers)), so it is the same on all replicasets. Right
  after bootstrap the space is empty: on the chancellery it is filled by the
  first cluster journal transaction (see [cluster
  initialization](#cluster-initialization)), and on the other replicasets by
  the cluster state snapshot on join (see [joining a
  replicaset](#joining-a-replicaset)).
- `box.space._cluster_replicasets` -- a global system space, the registry of
  the cluster replicasets (see [replicaset registry](#replicaset-registry)).
  Like the identifier of `_cluster_schema`, its identifier is taken from the
  system space range, and it is filled the same way: by cluster journal
  transactions on the chancellery and by the snapshot on join.
- `box.space._cluster_gc_consumers` -- a replicaset system space. It is used
  only in the chancellery: the chancellery master stores the applied CSNs and
  the state of the other replicasets in it, and the chancellery replicas get
  them through the WAL (see [delivery and catch-up](#delivery-and-catch-up)).

Creating these spaces is a regular schema change of the replicaset on its
bootstrap (or schema upgrade), not a cluster journal transaction: it does not
get a CSN.

### Identifiers

Identifiers of cluster spaces are the same on all replicasets and are
allocated by the chancellor from a separate range. Currently space
identifiers are split as follows (see `box_generate_space_id()`):

- `[0, BOX_SYSTEM_ID_MAX = 511]` -- system spaces;
- `[BOX_SYSTEM_ID_MAX + 1, BOX_SPACE_ID_TEMPORARY_MIN = 2^30)` -- replicaset
  spaces by default;
- `[BOX_SPACE_ID_TEMPORARY_MIN, BOX_SPACE_MAX = 2^31 - 2]` -- temporary spaces
  by default.

The range for cluster spaces is taken from the upper part of the replicaset
space range, so as not to intersect with the temporary space range:

- `[BOX_SYSTEM_ID_MAX + 1, 2^29)` -- replicaset spaces by default;
- `[2^29, BOX_SPACE_ID_TEMPORARY_MIN)` -- cluster spaces (both global and
  sharded);
- `[BOX_SPACE_ID_TEMPORARY_MIN, BOX_SPACE_MAX]` -- temporary spaces by
  default, unchanged.

Like the temporary space range, this is a *default* range: it rules out a
clash with identifiers that the replicaset allocates itself, but does not
strictly guarantee that they do not intersect. A user can still explicitly set
an identifier of a replicaset space from the cluster range, and such spaces may
already exist on existing instances. A clash of identifiers, like a clash of
names, leads to a cluster replication failure on the replicaset where it
happened (see restriction (3) in [restrictions](#restrictions)). So on upgrade
the existing spaces from the cluster range need no special handling, and the
chancellor can skip identifiers that are already taken on it.

The replication group of a space is not encoded in its identifier: it is
determined by the space metadata (`type` in `_space`). This is how the
chancellor determines whether a transaction is a cluster one, and the source
does not need the group: it filters the WAL of the chancellery by the CSN mark
in the rows (see step 3 of [writing a cluster journal
transaction](#writing-a-cluster-journal-transaction)). It is a lookup of the
space by identifier in the TX thread, which is done anyway when a row is
executed or applied.

Global system spaces (`box.space._cluster_schema`,
`box.space._cluster_replicasets`) get identifiers from the system space range,
like the other system spaces created on bootstrap. Unlike the cluster range,
it is guaranteed to be free on any instance, since a user cannot create a
space in it, so the identifiers of these spaces are the same on all
replicasets, including after an upgrade.

Cluster functions are functions created on the chancellor and distributed by
the cluster journal, for example to be used as triggers of global spaces (see
[cluster functions](cluster_triggers.md#cluster-functions)). Their identifiers
are allocated the same way, from a separate default range of function
identifiers, and the kind of a function is determined by its metadata in
`_func`.

Identifiers of cluster users and roles are also allocated from a default
range, `[2^30, 2^31)`, far from the identifiers of replicaset users, which grow
from 32. `BOX_USER_MAX` limits not the identifiers but the number of users and
roles, and is increased from 32 to 64. The chancellor allocates the minimal
identifier from the range that is not taken on the chancellery, without a
guarantee that there is no clash on the other replicasets.

The alternative where identifiers of cluster spaces differ between replicasets
is described in [different cluster space identifiers on
replicasets](#different-cluster-space-identifiers-on-replicasets).

### Maintaining the cluster journal

Cluster journal transactions (changes of metadata of cluster spaces and writes
to global spaces) form their own *logical* cluster journal. There is no
separate cluster WAL: the cluster journal rows are stored only in the WALs of
replicasets.

The cluster journal is maintained by the chancellery: a cluster journal
transaction is committed when it is confirmed (CONFIRM) in the chancellery as
a regular synchronous transaction, that is, when it gets the quorum of this
replicaset. The other replicasets do not participate in the commit: they
receive only already committed cluster journal transactions and apply them
(see [writing a cluster journal
transaction](#writing-a-cluster-journal-transaction)). So there is no separate
cluster quorum, and unavailability of any replicaset other than the
chancellery affects neither the commit of cluster journal transactions nor
the local writes of the other replicasets.

> Note: the durability of committed cluster journal transactions is
> determined only by the chancellery. A transaction that is committed but not
> yet delivered to the other replicasets exists only on the chancellery nodes
> that received it (in the worst case, exactly the chancellery quorum). If the
> data on all these nodes is lost, the transaction is lost. So the chancellery
> replicas are recommended to be placed in several physical locations, so
> that a failure in one location does not lead to a loss of the chancellery
> quorum.

Each transaction in the cluster journal has an index, called the cluster
sequence number (CSN). So some transactions in a replicaset WAL bump the CSN
in addition to the LSN:

![Cluster and local rows in the WAL of the chancellery and of the replicaset
rs-2](cluster_journal_wal.svg)

In the WAL of the chancellery (rs-1) cluster journal transactions are mixed
with local ones. The source delivers to the other replicasets only confirmed
cluster journal transactions (CSN 41 and 42), skipping local transactions and
the not yet confirmed transaction with CSN 43. On the replicaset rs-2 (with
synchronous replication) the delivered transactions are executed again as
synchronous transactions of rs-2: they get LSNs of rs-2 and are confirmed by
the own CONFIRM of rs-2, while the CSN is kept.

The CSN is assigned by the chancellor when the transaction is written to the
WAL of the chancellery. If an uncommitted transaction is rolled back (for
example, on a chancellery master change), its CSN can be taken by the next
transaction. This is safe, since uncommitted transactions do not leave the
chancellery: outside of it a CSN unambiguously identifies a committed
transaction.

Each node applies the cluster journal in CSN order without gaps and
reordering. So by the time a transaction with CSN = n is applied on a node, all
cluster journal transactions with CSN \< n are applied on it. In particular,
when a rename of a cluster space is applied on a node, all the preceding
transactions that touched this space are already applied. The exception is
joining a replicaset: the last transaction of the snapshot apply moves the CSN
of the replicaset directly to the snapshot CSN s (see [joining a
replicaset](#joining-a-replicaset)), and starting from s + 1 the journal is
applied without gaps.

#### CSN storage

The approach is borrowed from the earlier proposal (Clusterwide replication),
where a pair `replicaset_id : replicaset_lsn` (a cluster vclock) is used
instead of the CSN. Since the cluster journal is maintained only by the
chancellery, one number is enough -- the CSN.

- **CSN in WAL rows.** The `IPROTO_CSN` field is added to the xrow header. All
  rows of a cluster journal transaction get it: in the WAL of the chancellery
  when the chancellor writes them, on the other replicasets when the
  replicaset master executes the transaction again (the CSN is kept, see step
  4 of [writing a cluster journal
  transaction](#writing-a-cluster-journal-transaction)). So a cluster row has
  two positions: `replica_id : lsn` for the replication inside the replicaset
  and the CSN for the cluster journal. Rows of local transactions do not have
  the `IPROTO_CSN` field. By this field the source distinguishes cluster rows
  (step 3), and the replicas of a replicaset get the CSN together with the
  rows.
- **Term in WAL rows.** Together with `IPROTO_CSN`, rows of a cluster journal
  transaction get the `IPROTO_CSN_TERM` field -- the term of the chancellery
  limbo in which the chancellor wrote the transaction (step 1 of [writing a
  cluster journal transaction](#writing-a-cluster-journal-transaction)). The
  replicaset master keeps it when executing the transaction again, the same
  way as the CSN. A node stores the pair `{term, csn}` of the last written
  cluster journal transaction and recovers it the same way as the CSN. Terms
  do not decrease as the CSN grows: if a receiver sees a transaction with a
  term less than the stored one, applying the cluster journal stops with the
  `CLUSTER_JOURNAL_DIVERGED` error (`status = stopped`, see
  [box.info.cluster](#boxinfocluster)).
- **The CSN of a node is recovered the same way as the vclock.** In the header
  (meta) of the snapshot and of xlog files the pair `{term, csn}` of the last
  written cluster journal transaction is stored next to the vclock, and on
  recovery the node advances it by the rows with `IPROTO_CSN` from the WAL.
  So no separate system space for the CSN is needed, and a new instance joined
  inside a replicaset gets the CSN together with the snapshot. In a
  synchronous replicaset (including the chancellery) the written and the
  confirmed CSN in a snapshot are equal: a snapshot is created only after all
  synchronous transactions written before it are confirmed. In an
  asynchronous replicaset a transaction is considered confirmed right after it
  is written to the WAL, so the CSN in a snapshot can include transactions
  that did not reach the replicas and are lost on a master change. This is
  one of the anomalies of asynchronous replication (see [replicaset
  replication mode](#replicaset-replication-mode)). The confirmed CSN is not
  stored separately: on recovery it advances together with the limbo by the
  CONFIRM rows.
- **Written and confirmed CSN.** A node distinguishes the last CSN written to
  the WAL (`box.info.cluster.written_csn`, the `read vclock` in the earlier
  proposal) and the last CSN confirmed in the replicaset
  (`box.info.cluster.csn`). The confirmed CSN advances to the written one on
  CONFIRM, and on a rollback of a cluster journal transaction in the
  replicaset the written CSN returns to the confirmed one. When connecting to
  the source, the replicaset master reports the written CSN: otherwise after a
  restart a master whose cluster journal transaction is written but still
  waits for the quorum in the limbo would receive it from the source again.
  If a cluster journal transaction is rolled back in the replicaset (for
  example, on a master change), the master reconnects to the source with a
  decreased written CSN and receives it again.
- **Backward compatibility of meta.** Old versions skip unknown meta keys of
  the snapshot and xlog files with a warning, and unknown xrow header fields,
  including `IPROTO_CSN` and `IPROTO_CSN_TERM`, without a warning. So files of
  the new version are readable by the old one, and the CSN in them is ignored.
  Besides:
  - the pair `{term, csn}` is written to meta only if the node has a cluster
    journal (`box.space._cluster_schema` is not empty). A node without a
    cluster journal writes meta in the old format, and the absence of the key
    means the absence of a cluster journal, not CSN = 0;
  - an old version reads no more than `XLOG_META_LEN_MAX` bytes of meta and
    does not open the file without the terminating empty line within this
    limit. The new key is two numbers, about 50 bytes, but the resulting meta
    size must not exceed this limit of the old versions.

  The upgrade and downgrade order is described in [upgrade and
  downgrade](#upgrade-and-downgrade).

#### Chancellor

The *chancellery* is the replicaset through which the cluster journal is
written. It is fixed in the cluster configuration (see
[configuration](#configuration)). The *chancellor* is the current master of
the chancellery: it executes cluster journal transactions. The chancellor is
not elected separately, so a chancellor change is a chancellery master change,
which follows the regular rules of the replicaset (Raft elections or manual
promotion).

A committed cluster journal transaction got the chancellery quorum, so by the
regular rules of synchronous replication it is present on any new chancellor.

The *cluster term* is the term of the synchronous queue (limbo) of the
chancellery.

That a committed transaction is present on any new chancellor holds only as
long as the quorums of the old and the new chancellor intersect. Inside a
replicaset a violation of this is caught by the term as `SPLIT_BRAIN`, but a
cluster journal transaction may by then already be delivered to other
replicasets, and there is nothing to roll it back with there. For example,
with `election_mode = 'off'` and a manual `box.ctl.promote()`, or with a
lowered `replication.synchro_quorum`, the old chancellor can write CONFIRM for
a transaction that the new chancellor rolled back, and assign its CSN to
another transaction. Then different replicasets would have different
transactions under the same CSN. So:

- The chancellery must use Raft elections (`replication.failover =
  'election'`, that is, `election_mode` is not `'off'` on all its instances),
  and `replication.synchro_quorum` cannot be less than a majority of the
  chancellery instances. The other failover modes, including `'supervised'`,
  are not supported for the chancellery in the first implementation (see
  restriction (3) in [restrictions of the initial
  implementation](#restrictions-of-the-initial-implementation)). A
  configuration where a replicaset with `cluster.is_chancellery: true`
  violates these requirements is rejected, as for the replication mode (see
  [replicaset replication mode](#replicaset-replication-mode)). This rules out
  a divergence as long as Raft works correctly.
- Cluster journal transactions carry the term in which the chancellor wrote
  them, and the receivers check it (see [CSN storage](#csn-storage) and
  [subscribing to the cluster
  journal](#subscribing-to-the-cluster-journal)). This does not fix a
  divergence if it still happened (for example, due to a configuration or
  implementation error), but turns a silent corruption of the cluster state
  into an explicit stop of applying the cluster journal with an error.

While the chancellery is completely unavailable, writes to cluster spaces are
impossible until it recovers. The other replicasets keep working meanwhile:
they read global spaces and perform local writes.

#### Storing the chancellery

The configuration is applied by each instance independently, so by itself it
cannot guarantee that the chancellery does not change. The chancellery is
stored in the cluster state -- in the global system space
`box.space._cluster_schema` (similar to `_schema`), which stores the cluster
parameters as key-value pairs:

```lua
-- Identifier of the cluster journal, generated on the cluster initialization.
{'uuid', 'c1e0...'}
-- The chancellery: name and UUID.
{'chancellery', 'replicaset-002', '5a8f...'}
```

A write to this space is a cluster journal transaction, so the chancellery is
known on all nodes that applied the cluster journal and is the same on them.
On each node where it is already known, applying the configuration checks
`cluster.is_chancellery` against the stored value:

- if the configuration sets another replicaset as the chancellery, the
  configuration is rejected: on start the instance does not start, and on a
  configuration reload an error is raised and the stored value stays in
  effect;
- if the name matches but the replicaset UUID differs (the replicaset was
  recreated with the same name), it is an error too: the new replicaset has no
  cluster journal and cannot be the chancellery.

The identifier of the cluster journal (`uuid`) is stored on each replicaset
together with the cluster state and is passed when connecting to the
chancellery. The chancellery rejects a connection with another identifier: this
way a replicaset from another cluster (or a replicaset initialized with
another chancellery) cannot apply a foreign cluster journal.

The `uuid` and `chancellery` records in `box.space._cluster_schema` are
written only by the core: on the cluster initialization (see [cluster
initialization](#cluster-initialization)). A write to this space through the
regular API, including by a user with `admin` privileges, fails, since
changing these records would effectively change the chancellery or the cluster
journal.

#### Replicaset registry

The cluster membership is stored in the global system space
`box.space._cluster_replicasets`, one record per replicaset. It is an
analogue of the `_cluster` space from the earlier proposal, but the existing
`_cluster` (the registry of replicaset instances) is not renamed: user scripts
access it by name (for example, `box.space._cluster:delete(id)` when removing
a replica), and keeping the old name via a `compat` option would not work,
since it would be taken by the new space.

```lua
-- UUID and name of the replicaset.
{'7b3d...', 'replicaset-003'}
```

The configuration is applied by each instance independently, so the
chancellery instances could decide differently whether a replicaset is a part
of the cluster (for example, during a configuration reload). The registry is
changed only by cluster journal transactions from the chancellery, so the
cluster membership changes at a certain CSN and is the same on all nodes that
applied the journal.

- **Registration.** The chancellery is written to the registry by the first
  cluster journal transaction (see [cluster
  initialization](#cluster-initialization)). The other replicasets are
  registered on the first connection to the chancellery, if they are in the
  cluster configuration but absent from the registry: when a new replicaset
  joins or an excluded one returns (see [joining a
  replicaset](#joining-a-replicaset)). The source passes the request to the
  chancellor the same way as the applied CSNs (see [delivery and
  catch-up](#delivery-and-catch-up)): in the acks that it sends to the master
  as a replica, as a record with the name and the UUID of the replicaset but
  without a CSN. The chancellor checks the name against its configuration and
  writes the UUID and the name by a cluster journal transaction. The source
  answers the join or the subscription only when it sees this registration
  confirmed in its WAL. No new connection or request type inside the
  chancellery is needed for that.
- **Removal.** When a replicaset disappears from the configuration of the
  chancellor, the chancellor removes its record by a cluster journal
  transaction (see [excluding a replicaset](#excluding-a-replicaset)). The
  other chancellery instances follow the registry, not their copy of the
  configuration. The record of the chancellery is not removed.
- **Connection checks.** The chancellery instances accept connections and
  applied CSN reports only from replicasets in the registry, by UUID. A
  connection with a name that is already registered with another UUID is
  rejected with an error. This way recreating a replicaset with the same name
  cannot be confused with a configuration error that gave the same name to two
  live replicasets. To recreate a replicaset with the same name, the operator:
  1. removes the name from the cluster configuration, and the chancellor
     removes the old record from the registry;
  2. returns the name to the configuration, and the new replicaset is
     registered with its UUID on connection.

The registry is written only by the core: by the chancellor on registration
and removal of a replicaset. A write to `_cluster_replicasets` through the
regular API, including by a user with `admin` privileges and on a replicaset
master detached from the chancellery, fails: otherwise the cluster membership
would change without being checked against the configuration of the
chancellor, or would diverge from the membership on the chancellery.

The registry stores only the cluster membership, which changes rarely. The
applied CSNs change often and are stored separately, in the replicated space
`_cluster_gc_consumers` of the chancellery, which the master updates lazily
(see [delivery and catch-up](#delivery-and-catch-up)).

#### Cluster initialization

The chancellery is always the first in the cluster: only it can start the
cluster journal, and the other replicasets must be joined to the cluster
through it.

1. The chancellery is bootstrapped as a regular replicaset. Its cluster system
   spaces are created together with the other system spaces (see
   [implementation](#implementation)) and are empty, CSN = 0.
2. The chancellery master, which has `cluster.is_chancellery: true` and an
   empty `box.space._cluster_schema`, executes the first cluster journal
   transaction with CSN = 1. It writes the identifier of the cluster journal
   and the chancellery to `box.space._cluster_schema`, and the record of the
   chancellery to `box.space._cluster_replicasets` (see [replicaset
   registry](#replicaset-registry)). It is a regular cluster journal
   transaction: it is committed by the chancellery quorum.
3. Until the transaction with CSN = 1 is committed, the cluster journal is
   considered not initialized: writes to cluster spaces and DDL of them fail,
   and the other replicasets wait for the initialization.
4. The other replicasets join the same way as any new replicaset (see [joining
   a replicaset](#joining-a-replicaset)): they receive a cluster state snapshot
   at some CSN = s >= 1 and then the cluster journal.

This works the same way as the bootstrap of a regular replicaset, where the
users from `credentials` are created by the bootstrap leader: right after
bootstrap it is alone in `_cluster`, so the election quorum and the default
synchronous quorum (`N / 2 + 1`) are equal to 1, and cluster journal
transactions are committed without replicas. Replicas connecting under a cluster
user `iproto.advertise.peer` get an authentication error until it is created by
a cluster journal transaction and retry the connection, as now. If
`replication.synchro_quorum` is set to a number greater than 1, the master
cannot commit a synchronous transaction alone, and such a user will not appear;
then `iproto.advertise.peer` is set in `credentials`.

If `box.space._cluster_schema` of the chancellor is already not empty, the
initialization is not performed: the cluster journal continues from the last
CSN. The initialization is performed only by the master, so a chancellor
change during the initialization does not lead to two transactions with CSN =
1: the transaction of the old master is either present on the new master or is
rolled back by PROMOTE, and then the new master performs the initialization.

> Note: the check against the stored chancellery is possible only after the
> initialization. If another replicaset is set as the chancellery in the
> configuration before the initialization, both of them can start their own
> cluster journal. This does not mix the journals: they have different
> identifiers, and a replicaset that applied one journal cannot connect to the
> chancellery of the other. Besides, the former chancellery detects the
> mismatch with the stored value on the next configuration apply and rejects
> it.

#### Writing a cluster journal transaction

Writing a cluster journal transaction with CSN = c:

1. The chancellor executes the transaction, assigns CSN = c to it and writes
   it to the WAL of the chancellery as a synchronous one through `txn_limbo`.
2. When the transaction gets the chancellery quorum, the chancellor writes
   CONFIRM, and the transaction becomes committed in the cluster journal. The
   client gets the response after CONFIRM, so on the chancellor the client
   sees its write immediately. Before CONFIRM the transaction can be rolled
   back under the regular rules of synchronous replication, for example on a
   chancellor change.
3. The committed transaction is delivered to the masters of the other
   replicasets: the source reads the WAL of the chancellery and sends only
   confirmed cluster journal transactions (rows with a CSN), skipping local
   transactions of the chancellery and not yet confirmed rows (see
   [subscribing to the cluster
   journal](#subscribing-to-the-cluster-journal)).
4. The replicaset master does not replicate the received rows as is, but
   executes the transaction again in its WAL as a transaction of its
   replicaset, so it gets an LSN of this replicaset. In a replicaset with
   synchronous replication it is a synchronous transaction (for asynchronous
   replicasets see [replicaset replication
   mode](#replicaset-replication-mode)). When the transaction gets the
   replicaset quorum, the master writes CONFIRM, and the transaction becomes
   confirmed in the replicaset (for the visibility before that see [reading
   global spaces](#reading-global-spaces)).
5. After the confirmation in its replicaset, the replicaset master reports
   the applied CSN = c to its source -- the chancellery instance from which it
   receives the cluster journal (the master or a replica). The source forwards
   this information to the chancellery master, which stores it in a
   replicated space (see [delivery and catch-up](#delivery-and-catch-up)).
   Besides, the replicaset master reports its state of applying the cluster
   journal (`status` and `error`) to the source on each change: when it stops
   on an apply error (for example, of the transaction with CSN = c + 1, when
   there will be no new applied CSNs), when it is detached from the
   chancellery and when it returns to `running`. The state is forwarded and
   stored the same way as the applied CSN. These messages do not affect the
   commit: they are used only for the garbage collection of the chancellery
   WAL and for `box.info.cluster`.

Steps 3-5 are asynchronous to the client: the other replicasets see a
committed cluster journal transaction with a lag. No additional state of limbo
entries and no PROMOTE changes are needed: in each replicaset a cluster journal
transaction is a regular transaction of this replicaset (except for the written
CSN of the node, which is rolled back together with the transaction, see [CSN
storage](#csn-storage)).

So a cluster journal transaction adds no side effects beyond the usual ones
for a synchronous transaction: on the chancellery, while it waits for the
quorum, all the following chancellery transactions wait too, and they are
rolled back together with it; on the other synchronous replicasets it waits
only for the quorum of its replicaset and is never rolled back because of
events in other replicasets.

The cluster journal source for the other replicasets can be any chancellery
instance that has the needed xlog files: confirmed transactions are the same on
all its nodes. This is similar to how a replica in a full-mesh replicaset can
receive the WAL from any peer, not only from the master.

#### Subscribing to the cluster journal

The replicaset master receives the cluster journal from the source by an
`IPROTO_SUBSCRIBE` request, as a replica receives the WAL from a peer. It
executes the received transactions again as its own (step 4 of
[writing](#writing-a-cluster-journal-transaction)) and cannot roll them back on
a ROLLBACK of the chancellery, so it must receive only confirmed transactions.
For that the subscription to the cluster journal uses the
`IPROTO_SUBSCRIBE_TYPE = IPROTO_SUBSCRIBE_TYPE_CONFIRMED` subscription type
(see [subscribe_confirmed.md](subscribe_confirmed.md)): the relay delays a
synchronous transaction until CONFIRM is written to the WAL of the source, and
sends rolled back ones as NOPs. So the source can be any chancellery instance,
including a replica.

Here and below the replicaset master is its only writable instance
(`box.info.ro = false`), in a synchronous replicaset the limbo owner. It is
determined by the regular failover of the replicaset (`replication.failover`),
so a master change happens as now (see [master change](#master-change)). If
the configuration allows several writable instances (for example,
`replication.failover = 'off'` and several instances with `database.mode =
'rw'`), each of them would execute cluster journal transactions again, and the
same transaction would get into the WAL of the replicaset several times. So in
such a replicaset the cluster journal is not applied: the configuration module
raises an alert, and `box.info.cluster.status` is `stopped` with a
corresponding error.

The master connects to a chancellery instance by the URI of its
`iproto.advertise.peer`, as the instances of a replicaset connect to each other.
The password of the user from the URI is looked up in the configuration of the
chancellery instance: the configuration is common for the cluster, so it is known
to the master of any replicaset. The user needs the `replication` role on the
chancellery. A cluster `iproto.advertise.peer` user is recommended: then the same
credentials work on all replicasets. If the user is a cluster user, its password
must be known to the master, for example set explicitly in the URI (`login` and
`password`). The registration in the [replicaset registry](#replicaset-registry)
is performed over the same connection.

The following keys are added to the `IPROTO_SUBSCRIBE` body for the
subscription to the cluster journal:

- `IPROTO_START_CSN` (`MP_UINT`) -- subscribe to the cluster journal starting
  from the transaction following the passed CSN (the written CSN of the
  master, see [CSN storage](#csn-storage)). The relay sends only rows with
  `IPROTO_CSN`, skipping local transactions of the source. A subscription to
  the cluster journal of another type than `IPROTO_SUBSCRIBE_TYPE_CONFIRMED`
  is rejected with `ER_ILLEGAL_PARAMS`.
- `IPROTO_START_CSN_TERM` (`MP_UINT`) -- the term of the transaction with the
  CSN passed in `IPROTO_START_CSN` (see [CSN storage](#csn-storage)). The
  source finds the transaction with this CSN in its WAL and compares its term
  with the passed one. If the terms differ, the subscriber and the source have
  different transactions under the same CSN, and the subscription is rejected
  with `CLUSTER_JOURNAL_DIVERGED`: the subscriber stops applying the cluster
  journal (`status = stopped`) instead of continuing on top of a diverged
  history. The recovery requires a manual intervention (for example, a
  rejoin of the replicaset, see [joining a
  replicaset](#joining-a-replicaset)).
- `IPROTO_CLUSTER_JOURNAL_UUID` (`MP_STR`) -- the identifier of the cluster
  journal of the subscriber (see [storing the
  chancellery](#storing-the-chancellery)).

The subscriber is not a part of the chancellery. The subscription to the
cluster journal does not register it in `_cluster` of the source: it does not
get a `replica_id` in the chancellery and does not participate in its quorum,
like an anonymous replica (see [relation to anonymous
replicas](#relation-to-anonymous-replicas)). Instead of the replicaset UUID
check, the source checks `IPROTO_CLUSTER_JOURNAL_UUID` and the record of the
subscriber replicaset in the [replicaset registry](#replicaset-registry) (the
name and the UUID from `IPROTO_REPLICASET_NAME` and `IPROTO_REPLICASET_UUID`).
Retaining xlog files for the subscriber is described in [delivery and
catch-up](#delivery-and-catch-up). In acks the subscriber reports the applied
CSN, `status` and `error` instead of a vclock (step 5 of
[writing](#writing-a-cluster-journal-transaction)), as well as
`linearization_sync`, which the source answers in a heartbeat (see [reading
global spaces](#reading-global-spaces)).

##### Relation to anonymous replicas

An anonymous replica subscribes with `IPROTO_REPLICA_ANON = true`:

- it is not registered in `_cluster` and does not get a `replica_id`, its acks
  are not counted in the quorum (`relay_status_update` does not call `on_ack`
  for an anonymous replica);
- it does not receive Raft messages;
- it can subscribe to any instance of the replicaset, including a replica;
- it receives the same stream as a regular replica, including unconfirmed
  transactions, and keeps them in its limbo until CONFIRM;
- it retains the xlog files of the source by a WAL GC consumer keyed by the
  instance UUID, which is stored in `_gc_consumers` and is removed after
  `replication.anon_ttl` after the disconnect;
- it passes the same replicaset UUID check as a regular replica.

The subscription to the cluster journal, like an anonymous replica, does not
register the subscriber and does not participate in the quorum and Raft, but
it is not an anonymous subscription (`IPROTO_REPLICA_ANON = true`): almost
everything this flag defines is different for it. First of all, retention of
xlog files: the consumer of an anonymous replica is stored in `_gc_consumers`
by the instance UUID and only on the instance it is connected to, while the
subscription to the cluster journal retains them by a per-replicaset record in
the replicated space `_cluster_gc_consumers`, which all chancellery instances
take into account. So the subscription to the cluster journal is identified by
the `IPROTO_START_CSN` key, and `IPROTO_REPLICA_ANON` is not passed in it. The
differences:

| | Anonymous replica | Subscription to the cluster journal |
| --- | --- | --- |
| Subscriber replicaset | The same, the replicaset UUID is checked. | Another one, the cluster journal identifier and the [replicaset registry](#replicaset-registry) are checked. |
| Position | Vclock of the source. | CSN (`IPROTO_START_CSN`). |
| Sent rows | All. | Only cluster journal rows (with `IPROTO_CSN`). |
| Acks | Vclock. | Applied CSN, `status`, `error` and `linearization_sync`. |
| Retaining xlog files | A consumer per source instance, by the subscriber instance UUID, with a TTL. | A record per subscriber replicaset in the replicated space `_cluster_gc_consumers` of the chancellery, with a TTL while the replicaset lags and does not progress. |

##### Load on the source

Currently each relay works in a separate thread (`cord_costart()` in
`relay_subscribe()`): it reads xlog files itself, decodes
xrow headers and copies rows from the xlog buffer to the socket of the
subscriber. The subscription to the cluster journal uses the same relay, so
without changes on the source there will be a thread per subscribed
replicaset, and each of them reads and decodes the same xlog files
independently. The number of replicas in a replicaset is limited by
`VCLOCK_MAX = 32`, while the number of replicasets in a cluster can be larger,
so this may noticeably increase the CPU and disk load of the source. Solving
this problem is out of scope of this document and must be described in a
separate RFC.

#### Choosing the cluster journal source

In the first implementation the source is chosen by a manually set priority,
as in the earlier proposal (Clusterwide replication, the `box.cfg.chancellor`
option). The `cluster.sources` option (see [configuration](#configuration))
lists the chancellery instances in priority order. The replicaset master
connects to the first available instance from the list that has the needed
xlog files (see [delivery and catch-up](#delivery-and-catch-up)), and if there
is no such instance -- to any other available chancellery instance from the
cluster configuration. If the option is not set, the master connects to any
available chancellery instance.

The master switches to another source only if the current one is unavailable
or does not have the needed xlog files, and also returns to an instance with a
higher priority when it becomes available again. The option also sets the
priority for the linearization point request (see [reading global
spaces](#reading-global-spaces)), since it is sent to the source.

A source cut off from the chancellor (for example, by a network partition)
cannot cause a divergence or inconsistency of the state: it sends only
confirmed transactions, which are the same on all chancellery nodes. But it
stops receiving new transactions, and the replicaset receiving the journal
from it starts lagging until the source restores the connection to the
master. A strategy that switches the source in this case is described in
[ideas for the next
stages](#dynamic-choice-of-the-cluster-journal-source).

#### Replicaset replication mode

The [RFC on dedicated synchronous and asynchronous replication
modes](../11248-replication-mode.md) introduces the `replication.mode` option
(`box.cfg.replication_mode`): with `compat.box_cfg_replication_mode = 'new'`
all replicated transactions of a replicaset are either synchronous (`'sync'`)
or asynchronous (`'async'`), and they cannot be mixed in one replicaset. A
cluster journal transaction is applied in a replicaset as a regular
transaction of this replicaset, so its kind is determined by the mode of the
replicaset:

- The chancellery **must** use synchronous replication (`replication.mode =
  'sync'`): the commit of a cluster journal transaction is its confirmation by
  the chancellery quorum (see [writing a cluster journal
  transaction](#writing-a-cluster-journal-transaction)). A configuration where
  a replicaset with `cluster.is_chancellery: true` uses another mode is
  rejected.
- The other replicasets **should** use synchronous replication, but it is not
  mandatory. In a synchronous replicaset a cluster journal transaction is
  applied as a synchronous one, and steps 4-5 of [writing a cluster journal
  transaction](#writing-a-cluster-journal-transaction) are performed for it.
  In an asynchronous replicaset the master applies it as an asynchronous
  transaction and reports the applied CSN after writing it to its WAL, without
  waiting for the replicas. Such a replicaset is subject to the anomalies
  described below.

With `compat.box_cfg_replication_mode = 'old'` there is no replicaset mode: on
the chancellery a cluster journal transaction is always synchronous (the
chancellor forcibly makes it synchronous, see [DDL](#ddl)), and on the other
replicasets it is applied as synchronous if the limbo of the replicaset has an
owner, and as asynchronous otherwise. Mixing synchronous and asynchronous
transactions in one replicaset by itself leads to `SPLIT_BRAIN` on a master
change (see the RFC above), so such replicasets are recommended to be switched
to the `'new'` mode, and until then all spaces on the chancellery, including
replicaset spaces, should be created synchronous (`is_sync = true`).

Synchronous apply is needed for two reasons:

1. The applied CSN report (step 5) must survive a replicaset master change:
   otherwise the chancellery may remove xlog files with a transaction that the
   new replicaset master did not receive.
2. After a replicaset master change all its replicas must see cluster journal
   transactions in the same order relative to local transactions.

In an asynchronous replicaset the following anomalies are possible, in
addition to the usual anomalies of asynchronous replication (loss of a
transaction whose commit was acknowledged to the client, and reading stale
data after a master change):

- **Loss of a cluster journal transaction that cannot be received again.** The
  replicaset master applied a transaction with CSN = c and reported it to the
  chancellery, after which the chancellery removed the xlog files containing
  the transactions up to this CSN. If the master fails before the transaction
  reaches the replicas, the new master connects to the source with a CSN less
  than c, and the needed xlog files are already gone. The replicaset cannot
  continue applying the cluster journal and must be rejoined (see [delivery and
  catch-up](#delivery-and-catch-up)).
- **Applying a cluster journal transaction twice.** The old master applied a
  transaction with CSN = c, the new master did not receive it and applied it
  again, having received it from the cluster journal. When the old master
  returns, each of them receives the transaction of the other as a new one (it
  has an LSN of the other instance), and applying the same transaction twice
  leads to a replication conflict inside the replicaset. For example, a cluster
  journal transaction INSERT x fails with a duplicate key error on a node
  where x is already inserted.
- **Different order of cluster and local transactions.** The old master
  applied a local transaction L1 and then a cluster journal transaction C. The
  new master received C from the cluster journal before L1 from the old
  master. Then the old master has the order [L1; C], the new one -- [C; L1],
  and the replicas get the order that reached them first. If the transactions
  depend on each other (for example, C is a `truncate` or a format change of
  a space, and L1 is a write to this space), the states of the nodes diverge or
  the replication inside the replicaset stops.

All these anomalies affect only the asynchronous replicaset: the cluster
journal and the other replicasets do not depend on them. The recovery is
manual, as for any conflicts of asynchronous replication (the state of cluster
objects on the master can be fixed by [detaching it from the
chancellery](#manual-state-repair-detaching-from-the-chancellery)), or by a
rejoin of the replicaset to the cluster.

#### Master change

- A master change of a synchronous replicaset other than the chancellery
  follows the regular rules of synchronous replication (for asynchronous
  replicasets see [replicaset replication
  mode](#replicaset-replication-mode)): PROMOTE confirms the cluster journal
  transactions present on the new master, and the others are rolled back.
  Then the new master chooses a source (see [choosing the cluster journal
  source](#choosing-the-cluster-journal-source)), connects to it with its last
  CSN and receives the missing transactions.
- A chancellor change also follows the regular rules: committed cluster
  journal transactions are present on the new chancellor, and uncommitted ones
  are either confirmed by its PROMOTE or rolled back. The rolled back
  transactions were never delivered to the other replicasets, so nothing has
  to be rolled back there. The cluster journal source does not have to be the
  chancellor, so a chancellor change does not require the other replicasets to
  reconnect. If the source does change, the replicaset connects to the new
  source with its last CSN and its term. With Raft elections with a majority
  quorum (see [chancellor](#chancellor)) the CSN of a committed transaction
  identifies it unambiguously, and the term check on subscription detects a
  violation of this if it still happened.

### Errors applying cluster journal transactions

The chancellor executes a transaction itself, so an error of its execution is
a regular transaction error: it is returned to the client, and the
transaction does not get into the cluster journal.

Applying a committed cluster journal transaction on a master of another
replicaset (step 4 of writing) can fail, for example:

- due to lack of memory (`memtx_memory`), a WAL write error and so on;
- due to a name clash of a cluster space with a replicaset space (see
  [API](#api)) or of a cluster function with a replicaset function or a
  handler set from Lua (see [cluster
  functions](cluster_triggers.md#cluster-functions));
- due to a user trigger that made the state of a global space on the
  replicaset diverge from the chancellor;
- due to dropping a cluster object (a space, a function, a user, a role)
  referenced by local objects of the replicaset;
- due to a name or identifier clash of a cluster user with a replicaset user,
  or lack of a free user slot.

Then:

1. The transaction does not get into the WAL of the replicaset, and the
   replicaset does not report its CSN.
2. The cluster journal is not affected: the transaction is already committed.
   An error on one replicaset never leads to a rollback or a skip of a cluster
   journal transaction.
3. The replicaset stops at this transaction: its master logs the error and
   reflects it in `box.info.cluster`, and the following cluster journal
   transactions (with CSN \> c) are not applied, since the cluster journal is
   applied strictly in CSN order. Local transactions are not blocked
   meanwhile: the failed cluster journal transaction did not get into the WAL
   of the replicaset, so local transactions cannot break their ordering with
   it. The order is determined by the WAL: when the transaction is
   successfully applied later, it takes the position after the local
   transactions executed meanwhile, and this position is the same on all
   replicas. The replicaset lags behind the cluster by CSN meanwhile, and local
   transactions see cluster spaces in the state as of CSN = c - 1.
4. The replicaset may require a manual recovery by the operator (see
   [detaching from the
   chancellery](#manual-state-repair-detaching-from-the-chancellery)). The
   replicaset master periodically (with an increasing interval) retries
   applying the same transaction, and also retries it immediately on
   `box.ctl.detach_chancellery(false)` and after a commit of a local
   transaction changing system spaces (for example, dropping a replicaset user
   whose name clashes with a cluster one, or renaming a replicaset space).
   After the cause of the error is fixed, the transaction is applied, and the
   replicaset continues working.

Unlike on the master, on the replicas of any replicaset (including the
chancellery) an error applying a cluster journal transaction blocks local
transactions too: the cluster journal transaction is already written by the
master to the WAL of the replicaset and ordered with local transactions, and
the replica applies it by the applier as a part of the WAL. An error of its
apply is handled the existing way: the applier stops until an operator
intervenes, and the apply of the following local transactions is blocked with
it, since it is impossible to skip a cluster journal transaction without
breaking the fixed order.

### Manual state repair: detaching from the chancellery

To let the operator fix the state of cluster objects on a replicaset manually
(for example, after an error applying a cluster journal transaction or
anomalies of asynchronous replication), the replicaset master can be
temporarily detached from the chancellery. The idea is taken from the
discussion of the earlier proposal (Clusterwide replication), where such a
possibility was suggested as an alternative to a rejoin of the replicaset:

```lua
box.ctl.detach_chancellery(true)   -- detach from the cluster journal
-- arbitrary local changes of cluster objects
box.ctl.detach_chancellery(false)  -- attach again
```

`box.ctl.detach_chancellery(true)` on a master of a replicaset other than the
chancellery:

- stops applying the cluster journal: the master stops receiving cluster
  journal transactions from the source, and `box.info.cluster.status` becomes
  `detached`;
- allows arbitrary changes of cluster objects on this master: writes to global
  spaces, DDL of cluster spaces, changes of cluster users and grants. Such
  changes are regular replicaset transactions: they do not get a CSN, do not
  get into the cluster journal and are replicated only inside the replicaset.
  The restriction on [mixing cluster and replicaset
  objects](#mixing-cluster-and-replicaset-objects) does not apply to them:
  such a transaction can write both to cluster objects and to replicaset
  objects. The exception is the `uuid` and `chancellery` records in
  `box.space._cluster_schema` and the registry
  `box.space._cluster_replicasets`: they are not changed in this mode either
  (see [storing the chancellery](#storing-the-chancellery) and [replicaset
  registry](#replicaset-registry)).

`box.ctl.detach_chancellery(false)` returns the master to applying the cluster
journal from its last applied CSN. If the replicaset was stopped by an apply
error, the master immediately retries applying the same transaction (see step
4 in [errors applying cluster journal
transactions](#errors-applying-cluster-journal-transactions)).

Properties:

- `box.ctl.detach_chancellery()` can be called only by a user with `admin`
  privileges (or privileges on `universe`) and only on the replicaset master.
  The detach is not persisted: after a restart or a replicaset master change
  the new master applies the cluster journal as usual.
- The call is forbidden on the chancellery itself: its state is the cluster
  journal, and changes of cluster objects on it are cluster journal
  transactions.
- The core does not check that after manual changes the state of the
  replicaset matches the state of the cluster journal: this is the
  responsibility of the operator. If it diverges, the following cluster
  journal transactions may fail (see [errors applying cluster journal
  transactions](#errors-applying-cluster-journal-transactions)).
- Creating new cluster objects on a detached master (for example, a cluster
  space) is not forbidden, but their identifiers are allocated from the
  cluster range locally and can coincide with identifiers of objects that the
  chancellor creates later. Such a clash leads to an error applying a cluster
  journal transaction, and the operator is responsible for avoiding it.
- The detach does not allow skipping a cluster journal transaction: after
  attaching back, the failed transaction is applied again. So the operator
  fixes the state so that it is applied, instead of applying it manually.
- While the replicaset master is detached from the chancellery, the
  replicaset lags by CSN, and the chancellery retains xlog files for it (see
  [delivery and catch-up](#delivery-and-catch-up)).

Usage examples:

- a name clash of a cluster space with a replicaset space: the replicaset
  space is renamed or dropped (no detach is needed for that), after which the
  cluster journal transaction is applied;
- the state of a global space diverged from the chancellor (for example,
  because of a user trigger): the operator brings the tuples in line with the
  chancellor while the replicaset master is detached from the chancellery.

### Lagging replicasets and cluster membership

#### Delivery and catch-up

The cluster journal source for the other replicasets is the WAL of the
chancellery: there is no separate storage of the cluster journal. So the
chancellery keeps xlog files containing cluster journal transactions until all
replicasets that have a record in `_cluster_gc_consumers` apply them (see below
and step 5 in [writing a cluster journal
transaction](#writing-a-cluster-journal-transaction)). The requirement applies
to all chancellery instances, not only to the chancellor, since any of them can
be a source. On the other replicasets the WAL garbage collection does not
change.

A replicaset that has never reported an applied CSN (for example, it is
already in the configuration but its instances are not started yet, or it
waits for the cluster initialization) does not retain xlog files: it is not
joined to the cluster yet, it will receive a snapshot on join, and the xlog
files it needs are retained as a part of the join (see [joining a
replicaset](#joining-a-replicaset)). Otherwise adding a replicaset to the
configuration before starting it would stop the WAL garbage collection on all
chancellery instances.

A replicaset reports its applied CSN and its state (`status` and `error`) only
to its source. The source forwards them to the chancellery master in the acks
that it sends to the master as a replica anyway. If the source is the master
itself, this step is not needed.

The chancellery master stores the received values in the system space
`box.space._cluster_gc_consumers`, one record per replicaset. It is a regular
replicated space of the chancellery: a write to it is a chancellery
transaction, not a cluster journal one (it does not get a CSN and is not
delivered to the other replicasets). So the chancellery replicas receive the
values through the WAL like any data, and no separate channel to distribute
them inside the chancellery is needed. The records are identified by the
replicaset UUID, as in the [replicaset registry](#replicaset-registry), so a
replicaset recreated with the same name does not inherit the record of the old
one:

```lua
-- UUID and name of the replicaset, the last CSN applied by it, status, error.
{'7b3d...', 'replicaset-003', 1010, 'running', box.NULL}
```

The position of a consumer is a CSN, which is the same for all chancellery
instances. Only its projection to xlog files is local: each chancellery
instance retains its xlog files starting from the position corresponding to
the CSN from `_cluster_gc_consumers`, including for replicasets that receive
the journal not from it.

The master updates the applied CSN in the space lazily, on checkpoint. This is
safe, since applied CSNs only grow: a stale value only means that the
instances retain slightly more xlog files.

Exceptions that are written immediately:

- the first record about a replicaset: otherwise the replicaset would not
  retain xlog files until the lazy update (see below);
- a change of `status` and `error`: they change rarely, and `box.info.cluster`
  on the chancellery replicas must reflect them without a delay.

The WAL garbage collection takes into account only the values from
`_cluster_gc_consumers`, so a restart of an instance, including a restart of
all chancellery instances, changes nothing: after it the instance knows the
same values as before. While there is no chancellery master, the values are
not updated, and xlog files are retained by the last stored ones, which is
conservative and safe. The new master continues updating the same records by
the reports that the sources now forward to it.

A replicaset without a record has never reported an applied CSN (or its record
was removed by the TTL, see below) and does not retain the WAL.

The master removes the record when it applies the removal of the replicaset
from the [replicaset registry](#replicaset-registry). A record of a replicaset
that is not in the registry is not taken into account by the garbage
collection, so the gap between the removal from the registry and the removal
of the record does not matter.

Besides, the master removes the record by a TTL (`cluster.gc_consumer_ttl`,
see [configuration](#configuration)), as the WAL GC consumer of an anonymous
replica is removed after `replication.anon_ttl`. The TTL counts while the
replicaset lags and does not progress: from the moment the master last learned
about the progress of its applied CSN, if since then the applied CSN is less
than the last committed one. A replicaset that caught up with the journal or
keeps applying it does not lose its record, and an unavailable one or one
stopped on an apply error loses it after the TTL. The moment of the last
progress is stored only in the memory of the master: after a restart or a
master change the TTL counts anew, that is, xlog files are retained longer,
but not shorter than the TTL.

After the record is removed, the chancellery instances stop retaining xlog
files for the replicaset. If the replicaset returns before the xlog files it
needs are removed, it continues receiving the journal, and its record appears
again by the first record rule (see above); otherwise it must be rejoined (see
below). A rejoin is cheap: the snapshot contains only the cluster state, and
the local data of the replicaset, including shard data, is kept (see [joining
a replicaset](#joining-a-replicaset)). So there is no need to retain xlog files
forever for an unavailable replicaset.

On connection the replicaset master reports its last written CSN to the
source (see [CSN storage](#csn-storage) and [subscribing to the cluster
journal](#subscribing-to-the-cluster-journal)). The source reads its WAL
starting from the position corresponding to this CSN and sends committed
cluster journal transactions the same way as in step 3 of writing. Catching up
of a lagging replicaset does not differ from the regular delivery: it is the
same delivery with a large lag.

Both reading the WAL from a CSN position and the WAL garbage collection, which
works by vclocks of xlog files, require mapping a CSN to a position in the WAL
of the chancellery. For that the CSN in the xlog file header is used (see [CSN
storage](#csn-storage)): it is used to find the xlog file to read from or to
retain, and inside the file the needed transaction is found by a scan.

Unlike the LSN, the CSN in the WAL does not strictly increase: on a rollback
of cluster journal transactions the written CSN returns to the confirmed one,
and the next transactions get the same CSNs. The limbo can contain many
unconfirmed transactions, and the xlog rotation (by `wal_max_size`) does not
wait for it, so the transactions being rolled back can occupy several xlog
files in a row, and the CSNs in their headers are greater than the CSNs of the
transactions written after the rollback. So the CSN in the header only selects
the file to start the scan from:

- for a consumer with CSN = X it is the last xlog file whose header CSN is not
  greater than X. Since the headers are not monotonic, a binary search over
  them does not work, and the file is found by a pass from the newest xlog
  file to older ones;
- the selected file is never later than the file F containing the confirmed
  transaction X + 1 needed by the consumer: after it is written, the written
  CSN does not go below X + 1 (a rollback returns it only to the confirmed
  one, which is not less than X + 1), so the headers of all files after F are
  greater than X. Nothing is skipped, only an extra read is possible;
- the extra xlog files are the rolled back transactions between the selected
  file and F. They are retained and scanned, and their volume is limited by
  the limbo size (`replication.synchro_queue_max_size`).

The header stores exactly the written CSN, not the confirmed one. Headers with
the confirmed CSN would be monotonic, but could point to a file that is too
late: if the transaction X + 1 is written to the file F and the rotation
happened before its CONFIRM, the header of F + 1 would have X. Then for a
consumer with CSN = X the search would select F + 1 and skip X + 1.

Keeping xlog files does not guarantee that the needed part of the journal is
present on each chancellery instance. For example, an instance recently joined
to the chancellery received only a snapshot and has no xlog files before the
moment of its join. So, as a replica in a regular replicaset:

- if the source has no xlog files starting from the CSN of the replicaset, the
  source answers with an error, and the replicaset master tries another
  chancellery instance;
- if no chancellery instance has the needed xlog files, the lagging replicaset
  cannot catch up with the cluster journal and must be rejoined to the cluster
  (see [joining a replicaset](#joining-a-replicaset)): its cluster state is
  replaced by a snapshot, and the local data is kept. This is reflected in
  `box.info.cluster` (`status = stopped` with a corresponding error). When the
  rejoin starts is described in [joining a
  replicaset](#joining-a-replicaset).

> Note: a lag of any replicaset retains **all** xlog files of the chancellery
> starting from the first cluster transaction not applied by this replicaset,
> including all local transactions of the chancellery, not only the cluster
> ones. So a replicaset that is unavailable (or stopped on an error applying a
> cluster journal transaction) increases the disk usage on all chancellery
> instances, but no longer than `cluster.gc_consumer_ttl`.
>
> The TTL does not exclude the replicaset from the cluster: it stays in the
> registry and rejoins after returning if the needed xlog files are gone. The
> exclusion is still decided by the operator. To monitor the lag, the core
> provides the CSN lag of each replicaset and the volume of xlog files
> retained by the chancellery for each replicaset (see `csn_lag` and
> `retained_wal_size` in [box.info.cluster](#boxinfocluster)).

#### Excluding a replicaset

The operator excludes a replicaset by removing it from the cluster
configuration. The chancellor, having applied such a configuration, removes
the replicaset from the [replicaset registry](#replicaset-registry) by a
cluster journal transaction, and after this transaction is applied the
chancellery instances no longer keep xlog files for it. The exclusion does not
affect the commit of cluster journal transactions, since the other replicasets
do not participate in it. The chancellery itself cannot be excluded.

A connection of an excluded replicaset is rejected, since it is not in the
registry (the error is reflected in its `box.info.cluster`, `status = stopped`,
and the alert is raised: the rejection is permanent until the operator returns
the replicaset to the configuration). Otherwise the master of an excluded
replicaset, which stayed connected or connected again, would report its applied
CSN, a record about it would appear in `_cluster_gc_consumers` again, and the
chancellery would start retaining xlog files for it again.

> Note: an excluded replicaset can only be returned to the same cluster. Its
> cluster objects and `_cluster_schema` with the identifier of the old cluster
> journal stay on it, so it is currently impossible to use it separately from
> the cluster or to join it to another cluster. This is out of scope of this
> document.

#### Joining a replicaset

A new replicaset joins the cluster through a snapshot: on join it receives
from the chancellery a snapshot of the cluster state (metadata of cluster
objects and data of global spaces; shard data is not included), consistent at
some CSN = s, and then the cluster journal starting from CSN = s + 1, as on
catch-up. Before the join the replicaset is registered in the [replicaset
registry](#replicaset-registry), and the source creates the snapshot only
after the registration is confirmed, so s is not less than the CSN of the
registration, and the new replicaset sees itself in its copy of the registry.
Since the other replicasets do not participate in the commit, adding a
replicaset does not affect writes to cluster spaces.

The master requests the snapshot by the existing `IPROTO_FETCH_SNAPSHOT`
request (the join of an anonymous replica), which does not register the
requester in `_cluster` of the source. The `IPROTO_CLUSTER_SNAPSHOT = true` key
is added to the request body, as well as the name and the UUID of the
replicaset (`IPROTO_REPLICASET_NAME`, `IPROTO_REPLICASET_UUID`), by which the
registration is performed. The source sends the rows of the cluster state, and
then the pair `{term, csn}` for CSN = s and the identifier of the cluster
journal (`uuid`). After applying the snapshot the master subscribes to the
cluster journal by an `IPROTO_SUBSCRIBE` request with `IPROTO_START_CSN = s`
and `IPROTO_START_CSN_TERM` equal to this term (see [subscribing to the
cluster journal](#subscribing-to-the-cluster-journal)).

> Note: the registration is a cluster journal transaction, so a new replicaset
> cannot join (and an excluded one cannot return) while the chancellery has no
> master, for example during elections. An already registered replicaset
> reconnects to any chancellery instance even without a master.

The cluster state snapshot differs from the snapshot a new replica receives on
a join inside a replicaset:

- The snapshot contains only the confirmed state. A new replica of a
  replicaset receives a read view together with the limbo state and keeps
  working in the same limbo, so unconfirmed transactions in its snapshot are
  confirmed or rolled back together with the other replicas. A new replicaset
  has its own limbo: if the snapshot contained an unconfirmed cluster journal
  transaction that is rolled back later in the chancellery, it would stay in
  the new replicaset forever. So CSN = s is the last CSN confirmed on the
  source at the moment of the snapshot creation, and cluster journal
  transactions with a greater CSN are not included in the snapshot. For
  example, the source can create a read view at a moment when its limbo has
  no unconfirmed cluster journal transactions (cluster writes are rare), or
  use a read view that sees only confirmed changes.
- The xlog files starting from CSN = s + 1 are retained on the source from the
  moment of the snapshot creation, as on a replica join, until the new
  replicaset reports the first applied CSN (see step 5 in [writing a cluster
  journal transaction](#writing-a-cluster-journal-transaction)) and the first
  record about it, stored by the chancellery master, appears in
  `_cluster_gc_consumers` of the source (see [delivery and
  catch-up](#delivery-and-catch-up)). Otherwise the needed xlog files could be
  removed while the snapshot is being transferred and applied, or while the
  record about the new replicaset is not stored yet, and the new replicaset
  could not continue from CSN = s + 1. If the join is interrupted (for
  example, the source becomes unavailable), it starts anew, possibly with
  another source.

If `iproto.advertise.peer` is a cluster user, the replicas of the new
replicaset connect to the master only after it joins the cluster. As on the
[cluster initialization](#cluster-initialization), right after bootstrap the
master is alone in `_cluster`, so the snapshot is applied with a quorum of 1,
and the replicas get an authentication error until then and retry the
connection. The bootstrap of a new replicaset then depends on the availability
of the chancellery.

Applying the snapshot on the replicaset (the approach is borrowed from the
rebootstrap of the earlier proposal). The replicaset master does not apply the
snapshot as is, but turns it into data changes and writes them to its WAL as
regular transactions of its replicaset (synchronous in a synchronous
replicaset), so the replicas receive them by the regular replication inside
the replicaset:

1. First the metadata of cluster objects is applied (cluster spaces, indexes,
   users, grants, functions, including triggers), then the data of global
   spaces. So when global spaces are filled, global triggers are already in
   effect and are executed the same way as when a cluster journal transaction
   is applied (`box.session.type()` is `'applier'`): for example, an
   `on_commit` trigger can build an in-memory state from them, and triggers
   changing data must not change the snapshot tuples, which are already
   final.
2. For each received tuple the master generates an INSERT if there is no such
   key, and a REPLACE if the tuple differs.
3. Tuples of cluster objects and global spaces that are absent from the
   snapshot are deleted (DELETE); global spaces for which no tuple was
   received are truncated (`truncate`), and cluster objects absent from the
   snapshot are dropped after their data is deleted.
4. The changes are written in batches: the snapshot may not fit into one
   transaction. The last transaction gets `IPROTO_CSN = s` (see [CSN
   storage](#csn-storage)) and writes the `uuid` and `chancellery` rows to
   `box.space._cluster_schema`, so the CSN of the replicaset becomes equal to
   s only after the whole snapshot is applied. Until then
   `box.info.cluster.status` is `joining`, and global spaces on the replicaset
   can be in an intermediate state.

A replicaset is considered joined only when `_cluster_schema` has `uuid`. If
it is absent there after a restart or a master change, the join starts anew
automatically; this is safe, since the procedure is idempotent (see below).
Otherwise the new master, having seen a part of the snapshot, would connect to
the source as a joined replicaset with a CSN less than s and apply the cluster
journal on top of a partially applied snapshot. On a rejoin of an already
joined replicaset the `_cluster_schema` rows are already present, and the CSN
of the replicaset stays the same until the last transaction. If such a join is
interrupted, the master connects to the source with the previous CSN and gets
an error about the absence of the needed xlog files (`status = stopped`, as
before the rejoin), after which the rejoin starts again by the same rules (see
below).

The result of this procedure does not depend on what is already present on the
replicaset: it brings the cluster state of the replicaset to the state of the
snapshot. So an interrupted join is safe to restart even if a part of the
changes is already written, and the local data of the replicaset (replicaset
spaces and shards) is not touched by the join.

Applying the snapshot can fail for the same reasons as applying a cluster
journal transaction (see [errors applying cluster journal
transactions](#errors-applying-cluster-journal-transactions)): for example,
due to a name clash of a cluster space or user with a replicaset object, or
due to dropping a cluster object absent from the snapshot if local objects of
the replicaset reference it. Retrying the join does not help here, since it
performs the same changes again. Then the join stops: the error is reflected
in `box.info.cluster` (`status = stopped`), the operator fixes the cause, and
the join continues: the master retries it the same way as applying a
transaction (see step 4 there).

The chancellery does not remember which replicasets were excluded: on
exclusion the record about the replicaset is removed from the registry and from
`_cluster_gc_consumers` (see [delivery and catch-up](#delivery-and-catch-up)).
So a replicaset returning to the configuration is registered again on
connection (see [replicaset registry](#replicaset-registry)) and is then
handled like any other: if the xlog files starting from its last CSN are still
present on some chancellery instance, it continues from this CSN (the CSN of a
committed transaction identifies it unambiguously, so this is correct);
otherwise the source answers with an error, and the replicaset must be
rejoined (see [delivery and catch-up](#delivery-and-catch-up)). There is no
guarantee that a replicaset excluded for an indefinite time can be returned
without a rejoin.

A new instance in an already joined replicaset joins the regular way (a join
inside the replicaset): the cluster system spaces, global spaces and shards
are stored in the snapshot and the WAL of the replicaset, so the instance
receives them together with the other data of the replicaset, and applies the
cluster journal starting from the CSN the snapshot is at.

A rejoin of an already joined replicaset (for example, one that lagged so much
that no chancellery instance has the needed xlog files) is performed by the
same procedure: the replicaset master receives a snapshot and brings the
cluster state to it without removing the local data of the replicaset.

A rejoin is started the same way as a rebootstrap of a regular replica that
lags behind its replicaset (`replicaset_needs_rejoin()` on local recovery):

- On start the replicaset master asks the available chancellery instances
  from which CSN they keep xlog files (similar to `gc_vclock` in the ballot).
  If none of them has xlog files starting from the CSN of the replicaset, the
  master automatically performs a rejoin; otherwise it connects to the source
  as usual.
- While running, the master does not rejoin: having received an error about
  the absence of xlog files, it tries other chancellery instances and keeps
  retrying (`status = stopped`), like a replica on `XlogGapError`. The rejoin
  happens on the next start of the master or on a master change (the new
  master performs the same check as on start).
- A master [detached from the
  chancellery](#manual-state-repair-detaching-from-the-chancellery) does not
  rejoin: its cluster state could be fixed manually, and the snapshot would
  overwrite these changes (like a replica with local rows absent on the master
  is not rebootstrapped).

### Upgrade and downgrade

A chancellery can be added to an already running cluster, so the upgrade is
performed in two independent stages: upgrading the Tarantool version and
adding a chancellery. Each stage can be rolled back separately.

#### Upgrading the version without a chancellery

1. The instances are upgraded to the new version the regular way, then
   `box.schema.upgrade()` is executed on each replicaset. It creates empty
   cluster system spaces (`_cluster_schema`, `_cluster_replicasets`,
   `_cluster_gc_consumers`, see [implementation](#implementation)) as a
   regular schema change of the replicaset.
2. While no replicaset has `cluster.is_chancellery: true`, there is no cluster
   journal: transactions do not get `IPROTO_CSN` and `IPROTO_CSN_TERM`, and the
   meta of snapshots and xlog files is written in the old format (see [CSN
   storage](#csn-storage)). The files on disk do not differ from the files of
   the old version.

A downgrade at this stage is a regular Tarantool downgrade:
`box.schema.downgrade()` is executed on each replicaset, which drops the empty
cluster system spaces, after which the instances are restarted on the old
version. There are no new meta keys and xrow fields in the files, so the old
version reads them without warnings. If more than 32 users and roles were
created after the upgrade, `box.schema.downgrade()` refuses to run until their
number is reduced.

#### Adding a chancellery

Before adding a chancellery all instances of all replicasets must be upgraded
to the new version: the configuration module validates the whole cluster
configuration (`cluster_config:validate()` in `src/box/lua/config/init.lua`),
so an instance of the old version rejects a configuration with the `cluster`
section anywhere (`Unexpected field`). A replicaset where
`box.schema.upgrade()` is not executed (there are no cluster system spaces)
does not join the cluster: `box.info.cluster.status` is `stopped` with an
error pointing to the need of a schema upgrade, until the upgrade is done.

1. The operator sets `cluster.is_chancellery: true` for one replicaset, new or
   existing. Its master performs the [cluster
   initialization](#cluster-initialization) (the transaction with CSN = 1),
   after which the chancellery writes cluster journal transactions with
   `IPROTO_CSN` and `IPROTO_CSN_TERM`, and the meta of its snapshots and xlog
   files contains the pair `{term, csn}`.
2. The other replicasets [join](#joining-a-replicaset) the cluster and from
   then on also write the CSN to rows and meta.

xlog files written before the initialization do not contain a CSN in meta. To
find a position in the WAL (see [delivery and catch-up](#delivery-and-catch-up))
such a file is considered a file with CSN = 0 in the header: it contains no
cluster journal transactions, and the search by CSN does not go beyond the
first file after the initialization.

#### Downgrade after adding a chancellery

1. All cluster objects are dropped through the cluster journal.
   `box.schema.downgrade()` at this stage refuses to run while they exist, as
   for other features of the new version used in the schema: the old version
   does not know about cluster objects and can neither apply nor maintain
   them. It also refuses to run while there are more than 32 users and roles.
2. `box.schema.downgrade()` is executed on each replicaset, which drops the
   cluster system spaces. Like their creation, it is a schema change of the
   replicaset, not a cluster journal transaction. After that the node has no
   cluster journal, and new snapshots and xlog files are written in the old
   format.
3. The chancellery is excluded from the cluster configuration:
   `cluster.is_chancellery` and the other `cluster` options are removed, and
   the chancellery becomes a regular replicaset. This is mandatory anyway: the
   configuration of the old version does not know the `cluster` section and
   rejects it (`Unexpected field`). There is no cluster journal and no
   [replicaset registry](#replicaset-registry) at this moment, so the
   restriction that the chancellery cannot be
   [excluded](#excluding-a-replicaset) from a running cluster does not apply.
4. The instances are restarted on the old version. Snapshots and xlog files
   written before the downgrade still contain the pair `{term, csn}` in meta
   and the `IPROTO_CSN` fields in rows. The old version issues the `Unknown
   meta item` warning on them and ignores the CSN (see [CSN
   storage](#csn-storage)), and applies the transactions themselves as regular
   ones. The warnings disappear after these files are removed by the garbage
   collection.

A repeated upgrade after such a downgrade requires the last snapshot of each
instance to be created without a cluster journal: `box.snapshot()` on the old
version before the upgrade (or on the new one after `box.schema.downgrade()`,
step 2). Then:

- the recovery on the new version starts from this snapshot and the xlog files
  after it, which have no CSN, so the CSN of the old cluster journal is not
  recovered;
- the snapshot rotates the WAL, so there are always files without a CSN in
  meta between the xlog files of the old cluster journal and of the new one.
  They are considered files with CSN = 0 in the header, and the search of a
  position in the WAL goes from the newest xlog file to older ones and stops
  at the first header not greater than the CSN of the consumer (see [delivery
  and catch-up](#delivery-and-catch-up)). So neither reading nor the WAL
  garbage collection reaches the xlog files of the old journal, even if they
  are not removed yet.

Without such a snapshot the recovery would start from a snapshot with the CSN
of the old journal in its meta, and after the recovery the node would have the
CSN of the old journal with an empty `_cluster_schema`. This combination can
be detected at the end of the recovery, and the start can be rejected with an
error pointing to the need of a snapshot.

### box.info.cluster

The state of the cluster replication on a node is proposed to be shown in
`box.info.cluster`, similar to `box.info`. Currently `box.info.cluster`
contains only `name` (`box.cfg.cluster_name`, with
`compat.box_info_cluster_meaning = 'new'`, see `lbox_info_cluster()` in
`src/box/lua/info.c`): this field does not change, and the new fields are
added next to it. While the node has no cluster journal and the chancellery is
not set in the cluster configuration, the new fields are not shown, and
`box.info.cluster` looks as now.

```yaml
tarantool> box.info.cluster
---
- csn: 1042                    # the last CSN confirmed on this node
  written_csn: 1042            # the last CSN written to the WAL of this node
  committed_csn: 1042          # the last known committed CSN
  uuid: c1e0...                # identifier of the cluster journal
  status: running              # see the field description below
  ro: true                     # false only on the chancellor
  error:                       # set when status = stopped
  chancellor:                  # the current chancellor
    replicaset: replicaset-002 # the chancellery
    name: instance-003         # the chancellor instance
    term: 7                    # the cluster term
  source:                      # the cluster journal source for this node
    name: instance-004         # a chancellery instance
    csn: 1042                  # the last CSN confirmed on the source
    idle: 0.12
  replicasets:                 # an analogue of box.info.replication
    replicaset-002:
      master: instance-003
      csn: 1042
      csn_lag: 0
      retained_wal_size: 0
      status: running
    replicaset-003:
      master: instance-005
      csn: 1010
      csn_lag: 32
      retained_wal_size: 734003200 # bytes of xlog files retained for it
      status: stopped
      error:
        type: ClientError
        code: 123
        message: '...'
        csn: 1011              # CSN of the transaction that failed to apply
...
```

Fields:

- `csn` -- the CSN of the last cluster journal transaction confirmed on the
  node (visible on the `read-confirmed` level).

- `written_csn` -- the CSN of the last cluster journal transaction written to
  the WAL of the node, including a not yet confirmed one (see [CSN
  storage](#csn-storage)). The replicaset master connects to the source with
  it. Always `written_csn >= csn`; in an asynchronous replicaset they are
  equal.

- `committed_csn` -- the CSN of the last transaction whose commit in the
  cluster journal is known to the node: on the chancellery the last one
  confirmed in it, on the others the last one received from the cluster
  journal source. Always `committed_csn >= csn`.

- `uuid` -- the identifier of the cluster journal from
  `box.space._cluster_schema` (see [storing the
  chancellery](#storing-the-chancellery)). Empty until the node has
  initialized the cluster journal or joined the cluster.

- `status` -- the state of the cluster journal on the node:

  - `init` -- the cluster journal is not initialized yet: on the chancellery
    the transaction with CSN = 1 is not committed yet (see [cluster
    initialization](#cluster-initialization));
  - `joining` -- the replicaset waits for the cluster initialization or for
    the join to the cluster: it receives the cluster state snapshot (see
    [joining a replicaset](#joining-a-replicaset));
  - `running` -- the journal is being applied;
  - `stopped` -- the apply is stopped by an error (see `error`);
  - `detached` -- the replicaset master is detached from the chancellery, and
    applying the cluster journal is stopped (see [manual state repair:
    detaching from the
    chancellery](#manual-state-repair-detaching-from-the-chancellery));
  - `disconnected` -- there is no connection to the cluster journal source
    (for the other replicasets -- to any chancellery instance that has the
    needed xlog files).

- `ro` -- `false` on the chancellor after the cluster initialization (`true`
  on it too while `status = init`) and on a replicaset master detached from
  the chancellery (`status = detached`); cluster spaces can be written only
  when `ro = false`.

- `error` -- the last error applying a cluster journal transaction, including
  the CSN of this transaction.

- `chancellor` -- the current chancellor. There are no separate cluster
  elections, so instead of a section similar to `box.info.election` the
  following is shown:

  - `replicaset` -- the chancellery fixed in the configuration.
  - `name` -- the name of the instance that is the current chancellor (the
    chancellery master).
  - `term` -- the cluster term (the term of the chancellery limbo).

- `source` -- the cluster journal source for the node (see [writing a cluster
  journal transaction](#writing-a-cluster-journal-transaction)). The source is
  not necessarily the chancellor:

  - `name` -- the name of the chancellery instance from which the replicaset
    master of the node receives the cluster journal. On the chancellery the
    section is empty: its nodes receive the cluster journal as a part of the
    WAL of their replicaset.
  - `csn` -- the last CSN confirmed on the source, as reported by it.
  - `idle` -- the time in seconds since the last message from the source.

- There is no separate `synchro` section: a cluster journal transaction in a
  synchronous replicaset waits in the limbo of the replicaset, whose state is
  shown in `box.info.synchro`.

- `replicasets` -- the state of the cluster journal on the replicasets of the
  cluster, similar to `box.info.replication`. Since the participants of the
  cluster journal replication are replicasets, the state is shown per
  replicaset, not per instance; the state of individual instances inside a
  replicaset is visible in `box.info.replication` and `box.info.synchro` on its
  nodes. Fields:

  - `master` -- the current master of the replicaset, which represents it in
    the cluster journal replication.
  - `csn` -- the last CSN confirmed in the replicaset, as reported by its
    master to its source (see step 5 in [writing a cluster journal
    transaction](#writing-a-cluster-journal-transaction) and [delivery and
    catch-up](#delivery-and-catch-up)).
  - `csn_lag` -- the CSN lag of the replicaset behind the chancellery.
  - `retained_wal_size` -- the volume of chancellery xlog files in bytes that
    is retained because of the lag of this replicaset (see [delivery and
    catch-up](#delivery-and-catch-up)).
  - `status` and `error` -- the same as the top-level fields with these
    names, but for the replicaset master.

  The list of replicasets is taken from the [replicaset
  registry](#replicaset-registry) and is available on any node. The applied
  CSNs and the state of the replicasets are known on any chancellery instance:
  on the master by the last reports, on the replicas by
  `_cluster_gc_consumers`, where `csn` is updated lazily (see [delivery and
  catch-up](#delivery-and-catch-up)). On the nodes of the other replicasets
  these fields are set only for the own replicaset of the node.

Besides `box.info.cluster`, the state is reflected in the alerts of the
configuration module (`box.info.config.alerts`), so that `tt` and the existing
monitoring see it. On the replicaset master the module raises an alert:

- while `status = stopped`, with the error from `error` (an error applying a
  cluster journal transaction, absence of the needed xlog files on the
  chancellery, several writable instances, exclusion from the cluster and so
  on);
- while `status = detached`, so that the operator does not forget to return the
  master to applying the cluster journal.

The alert is cleared when `status` returns to `running`. The lag (`csn_lag`)
and `disconnected` do not raise alerts: these are regular temporary states,
which are tracked by monitoring through `box.info.cluster`.

## Ideas for the next stages

### Dynamic choice of the cluster journal source

To keep a replicaset from lagging while its source is cut off from the
chancellor, the following strategy can be used.

The master of each of the other replicasets maintains connections to all
chancellery instances, not only to the current source: through them it
receives the data for choosing the source. The cluster journal is transferred
only through the connection to the source, and the other connections are
lightweight. The list of chancellery instances is taken from the cluster
configuration.

Each chancellery instance publishes (for example, in the ballot, which the
instances already exchange on connection):

- its last confirmed CSN;
- whether it is connected to the limbo owner of the replicaset (always yes for
  the master itself).

By this data the replicaset master:

- chooses the source among the candidates -- instances that follow the master
  and lag behind the greatest confirmed CSN among them by no more than a
  threshold. Among the candidates the source is chosen randomly, preferring
  replicas: otherwise the master itself would almost always be chosen, and the
  load of delivering the cluster journal would not be spread over the
  chancellery instances;
- switches to another source if the current one is unavailable, does not have
  the needed WAL (see [delivery and catch-up](#delivery-and-catch-up)),
  stopped following the master or stopped being a candidate, having lagged
  behind the greatest CSN by more than the threshold; the threshold is needed
  so that the source does not change on small fluctuations of the lag;
- if no instance follows the master (for example, elections are in progress
  in the chancellery), stays on the current source: there is no better source
  anyway.

## Alternatives

### Global Raft

An approach where a cluster journal transaction is distributed synchronously
by a Raft instance covering the whole cluster.

Why it is rejected:

- Poor scaling: on a large cluster Raft may fail to elect a leader for an
  arbitrarily long time. The more participants there are, the more of them
  start voting simultaneously when the old leader fails, vote for themselves,
  and nobody wins. And this keeps retrying.

- Implementation complexity without clear benefits: nodes would have to
  maintain two parallel Rafts, which needs two limbos with parallel terms. One
  term per cluster is impossible: one malfunctioning replicaset could bump
  terms and reset leaders in all the other replicasets.

### Separate namespace for cluster spaces

An option was considered where cluster spaces (both global and sharded) and
replicaset spaces are in different namespaces: replicasets use separate system
spaces for cluster objects (`box.cluster.space._space`,
`box.cluster.space._index`), cluster spaces are created via
`box.cluster.schema` and are available via `box.cluster.space`, and
`box.schema` and `box.space` work only with replicaset spaces.

Why it might be needed:

- Names of cluster spaces and replicaset spaces do not conflict. In the main
  option creating or renaming a cluster space breaks cluster replication on a
  replicaset that has a space with the same name (see
  [restrictions](#restrictions) and [decisions](#decisions)).
- A shard of a sharded space is not created in `_space` of the replicaset, so
  creating a sharded space, like a global one, cannot fail because of the
  state of a replicaset.

Why it is rejected:

- It complicates the API: a second namespace appears with its own Lua API
  (`box.cluster.schema`, `box.cluster.space`), C API
  (`box_cluster_space_id_by_name`) and privileges in the configuration (a
  separate `cluster_spaces` key in `credentials`), and the user and the code
  working with spaces need to distinguish in which namespace to look for a
  space.
- If it is added, the namespace of a space must be determined by its
  identifier, otherwise the C API and IPROTO, which accept only the
  identifier, would have to be extended. For that the replication group would
  have to be encoded in the identifier, for example by reserving the 2 upper
  bits for it: 0 -- replicaset spaces, 1 -- global, 2 -- sharded, 3 --
  reserved, since `BOX_ID_NIL` falls into this value. Then identifiers of
  replicaset spaces are limited by `2^29 - 1`, which is incompatible with
  existing spaces with a greater identifier (including temporary spaces from
  the `BOX_SPACE_ID_TEMPORARY_MIN` range): they would have to be detected on
  upgrade, and either the upgrade would be forbidden or the old
  interpretation kept for them. In the main option this is not needed: the
  group is determined by the metadata (see [identifiers](#identifiers)).

### Different cluster space identifiers on replicasets

An option was also considered where the identifier of a cluster space does not
have to be the same on different replicasets: each replicaset allocates it
from its regular range when applying the cluster journal transaction creating
the space.

WAL rows refer to a space only by identifier: a DML request contains
`IPROTO_SPACE_ID` (see `xrow_encode_dml()`), and DDL is DML over system
spaces, whose tuples also contain the space identifier (`_space.id`,
`_index.id`, `_truncate.id`, `_space_sequence.id`, `_priv.object_id` for
grants on a space and so on). So before applying on a replicaset a cluster
journal transaction must be patched: the identifiers of cluster spaces on the
chancellery must be replaced with the identifiers of this replicaset both in
request headers and in system space tuples.

The transaction is patched by the applier on the replicaset master before
writing it to its WAL, and the mapping of chancellery identifiers to
replicaset identifiers is stored on the replicaset itself:

- The identifier of the space on the chancellery comes in the transaction
  creating the space: its `_space` tuple contains the identifier X on the
  chancellery. The replicaset master allocates a local identifier Y, replaces
  X with Y and stores X in the space options in the same transaction (for
  example, `cluster_id = X` in `_space`). No request to the chancellery is
  needed for that.
- The mapping X -> Y is built in memory from `_space` on recovery and is
  updated when creating and dropping a space is applied. Since X is stored in
  the `_space` row of the space itself, the mapping is written atomically with
  the space creation, is replicated inside the replicaset (the new master
  already knows it after a master change), does not change on rename, and is
  removed together with the space.
- On a join of a replicaset the cluster state snapshot contains the
  chancellery identifiers, and the mapping is filled the same way, when the
  snapshot is applied.
- In an asynchronous replicaset a space creation lost on a master change is
  applied again, possibly with another local identifier, and the mapping is
  written again in the same transaction.

Cluster journal transactions refer by identifier not only to spaces, but also
to cluster users and roles: `_user.id`, `_user.owner`, `_space.owner`,
`_priv.grantor`, `_priv.grantee`, as well as `_priv.object_id` for grants on a
user or a role. To avoid requiring a separate range for them, their
identifiers are patched the same way: the replicaset master allocates a local
identifier when applying the creation of a user or a role, stores the
chancellery identifier in the `_user` options (for example, `cluster_id = X`)
and builds a mapping for users from `_user` the same way as from `_space` for
spaces. Identifiers of cluster functions are patched the same way
(`cluster_id` in the `_func` options).

All identifiers in a cluster journal transaction are chancellery identifiers,
and only those present in the mapping are patched. Identifiers of objects
without `cluster_id` -- system spaces (`_space`, `_index`, ...) and built-in
users and roles (`guest`, `admin`, `public`, ...) -- are the same on all
replicasets and are not changed.

The replication group of a space, as in the main option, is determined by its
metadata (see [identifiers](#identifiers)). Besides the chancellor, it is
determined by the replicaset master when patching the transaction: this is
also a lookup of the space by identifier in the TX thread.

An option was also considered where the mapping is stored on the chancellery,
and the transaction is patched by the source before sending. It is more
complex: the local identifier is chosen by the replicaset, so the chancellery
learns it only from a report of the replicaset (for example, together with the
applied CSN). Until then the source cannot send this replicaset the
transactions touching the new space, that is, each space creation requires a
round trip to each replicaset. Besides, the mapping (replicasets x cluster
spaces) has to be stored on all chancellery instances, since any of them can
be a source, the snapshot has to be patched on join, and a change of the local
identifier in asynchronous replicasets has to be handled.

Why the option with different identifiers seems convenient:

- No separate identifier range is needed (neither for spaces nor for users),
  which narrows the default range for replicaset spaces (see
  [identifiers](#identifiers)).
- Turning an existing space into a cluster one does not require its
  identifier to be the same on all replicasets.
- Converting a replicaset user into a cluster one does not require changing
  its `uid` and rewriting grants and owners: it is enough to store
  `cluster_id` in `_user`.
- An identifier clash is impossible, including for objects created on a master
  detached from the chancellery (see [manual state repair: detaching from the
  chancellery](#manual-state-repair-detaching-from-the-chancellery)).

Drawbacks of the option with different identifiers:

- The identifier of a cluster space is not the same in the cluster: access to
  it by identifier through IPROTO (see [API](#api)) requires knowing the
  identifier on a particular replicaset. This is especially inconvenient for
  sharded spaces, which a router accesses on different replicasets.
- Each cluster journal transaction has to be patched when applied on each
  replicaset. The patching is ad hoc: all places where a transaction refers to
  an object by identifier (request headers, fields and options of system
  spaces) must be known, and this list must be maintained as new ones appear.
  If some identifier is not patched, the transaction is applied successfully
  but refers to a wrong or nonexistent object, and the cluster ends up in an
  invalid state that is hard to detect and fix.
- In an asynchronous replicaset a repeated apply of a space creation (see
  [replicaset replication mode](#replicaset-replication-mode)) can give
  different identifiers to the same cluster space on different nodes of the
  replicaset.

Why it is rejected: the drawbacks, first of all the fragility of the patching,
outweigh the benefits (see [decisions](#decisions)).
