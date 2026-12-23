# Triggers of cluster spaces

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

Triggers of global and sharded spaces are defined by the existing persistent
triggers (a function in `_func` with the `trigger` option) that are cluster
functions. **The API semantics changes:** `box.schema.func.create()` creates a
cluster function by default, and a replicaset function is created with
`type = 'per_replicaset'`. Cluster functions are created by cluster journal
transactions on the chancellor. Local triggers on cluster spaces (global and
sharded) are not needed: behaviour depending on the replicaset is defined by a
cluster trigger checking the replicaset name. A trigger whose kind does not
match the kind of the space is not attached to it, and an alert is raised.
Writes from triggers follow the restriction on mixing cluster and replicaset
objects in one transaction. The core does not require triggers to be
deterministic and idempotent, and their absence can break replication, as now
inside a replicaset: when a write is applied, the trigger is executed again
(`box.session.type()` is `'applier'`).

## User-visible changes

- **Incompatible:** `box.schema.func.create()` creates a cluster function by
  default, and a replicaset function requires the `type = 'per_replicaset'`
  option (see [the API semantics change](#cluster-functions)).
- New errors: creating, changing or dropping a cluster function not on the
  chancellor (see [cluster functions](#cluster-functions)); replacing or
  deleting the handler of a cluster function through the `trigger` module (see
  [the `trigger` module](#the-trigger-module)).
- Triggers of global spaces are executed on all nodes of the cluster,
  including when a cluster journal transaction is applied (see [execution of
  triggers](#execution-of-triggers)).
- Local triggers (replicaset functions and triggers set from Lua) on cluster
  spaces and cluster functions on replicaset spaces are not attached, and an
  alert is raised (see [binding triggers to
  spaces](#binding-triggers-to-spaces)).
- Cluster functions bound to events not related to a space (for example,
  `box.on_commit`) are executed on every node (see [binding triggers to
  spaces](#binding-triggers-to-spaces)).
- A replicaset function or a handler set from Lua with the name of a new
  cluster function stops cluster replication on the replicaset or the replica
  (see [cluster functions](#cluster-functions)).
- On the upgrade from vshard, local triggers of a space are replaced by
  cluster functions before the space is turned into a sharded one (see
  [triggers of sharded spaces](#triggers-of-sharded-spaces)).

## Execution of triggers

The `before_replace`, `on_replace`, `before_commit`, `on_commit` and
`on_rollback` triggers work for cluster spaces the same way as for replicaset
spaces. For global spaces they are executed on all nodes of the cluster,
including when a cluster journal transaction is applied on the replicasets
other than the chancellery and on replicas. For sharded spaces they are
executed on the nodes of the replicaset whose shard is written.

> Note: SQL triggers (`CREATE TRIGGER`, the `_trigger` space) are not covered
> by this document.

## Cluster functions

Triggers of global and sharded spaces are defined only through the
chancellor, by the existing persistent triggers: a function in `_func` with a
body and the `trigger` option listing the events it is bound to.

```lua
-- On the chancellor.
box.schema.func.create('t_on_replace', {
    body = 'function(old, new) ... end',
    trigger = 'box.space.t.on_replace', -- t is a global space
})
-- On any node, including a cluster without a chancellery.
box.schema.func.create('f', {body = '...', type = 'per_replicaset'})
```

> **The API semantics changes.** `box.schema.func.create()` creates a cluster
> function by default, and a replicaset function is created only with the
> `type = 'per_replicaset'` option. It is an incompatible change: existing
> code creating functions (for example, an initialization script, an
> application role or a module creating its functions on start) fails in any
> cluster, including a single instance, until the option is added to the call.
> Built-in modules do not create functions, and the configuration cannot
> describe them, so only application code is affected.

The kind of a function is set by the `type` option: `'global'` (the default)
is a cluster function, `'per_replicaset'` is a replicaset one, with the same
values and the same default as for users (see "Authentication and privileges"
in [documents](13888-builtin-sharding.md#documents)). In a sharded cluster a
function is usually needed on all nodes (a trigger of a cluster space, a
stored procedure called on any storage, a functional index or a constraint of
a cluster space), and the default matches it. It holds for a function in C
(`language = 'C'`) and for a function without a body calling a Lua function of
the application too: the definition of the function (its name, signature,
owner and grants) is the same on all nodes, while its code is deployed to all
nodes with the application, as now inside a replicaset. Creating a cluster
function not on the chancellor, including in a cluster without a chancellery,
fails (see below), so the result of a call without the option does not depend
on the node: it either creates a cluster function or fails.

> Note: the default differs from spaces: `box.schema.space.create()` without
> `type` creates a replicaset space (see [API](cluster_replication.md#api)).

The `_func` row of a cluster function is created, changed and dropped by a
cluster journal transaction only on the chancellor, like the `_space` row of a
cluster space. The binding to events is stored in the same `_func` row, so a
separate system space for bindings is not needed.

The kind is stored in the options of the `_func` row, and a replicaset
determines that a function is a cluster one by it, like the kind of a space by
`type` in `_space`. The kind is not derived from the events in `trigger`:
they reference a space by name, and such a classification would change without
DDL of the function (for example, when a space is created or renamed). It is
not derived from the identifier either: the identifier of a cluster function
is allocated from a separate default range (see
[identifiers](cluster_replication.md#identifiers)), but it is not strictly
guaranteed that replicaset functions do not get identifiers from this range.

Creating, changing or dropping a cluster function on a node that is not the
chancellor fails with `ER_READONLY`, except on a master detached from the
chancellery, which can change cluster functions arbitrarily, like other cluster
objects (see [manual state
repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)).

Function names are unique in `_func`, so if a replicaset has a replicaset
function with the name of a new cluster function, applying the creation of the
cluster function fails, and cluster replication on this replicaset stops (see
[errors applying cluster journal
transactions](cluster_replication.md#errors-applying-cluster-journal-transactions)).
Applying fails the same way on a node that has a handler set from Lua with this
name on an event of the function (on a replica, its replication stops): a
handler of a cluster function and a local handler never replace each other
silently (see [the `trigger` module](#the-trigger-module)). The operator drops
the conflicting replicaset function or handler, and replication continues.

### Binding triggers to spaces

A trigger is attached to an event of a space only if their kinds match:

- a cluster function -- to events of cluster spaces (global and sharded):
  otherwise its trigger would work with a replicaset space, which can have
  different definitions on different replicasets;
- a local trigger (a replicaset function or a trigger set from Lua on a
  node) -- to events of replicaset spaces: there are no use cases for local
  triggers on cluster spaces (see [local triggers](#local-triggers)).

Otherwise the trigger is not attached: it is not executed on this space, and
the node raises an alert while the mismatch exists. When the mismatch
disappears, the trigger is attached, and the alert is dropped.

An event references a space by name, so a mismatch can appear without DDL of
the function: a space with this name can be created, renamed or dropped
later, and a replicaset space with this name can exist only on some
replicasets. So the kinds are checked on each change of either side (DDL of
the function, setting a trigger from Lua, creating, renaming and dropping the
space), and none of these operations fails because of a mismatch: DDL on the
chancellor cannot check the replicaset spaces of all replicasets, and DDL of a
replicaset space should not depend on the events of cluster functions.

> For example, a cluster function has the `box.space.t.on_replace` event, and
> there is no space `t` yet. If a replicaset creates a replicaset space `t`,
> the trigger is not executed on it, and the nodes of this replicaset raise an
> alert. When a global space `t` is created on the chancellor instead, the
> trigger is attached on all nodes.

An event can also reference a space by identifier (for example,
`box.space[512].on_replace`). Identifiers of cluster spaces are the same on all
nodes (see [identifiers](cluster_replication.md#identifiers)), so such an event
works the same way as an event referencing a space by name.

> Note: if the [different cluster space
> identifiers](cluster_replication.md#different-cluster-space-identifiers-on-replicasets)
> alternative is picked, the identifier of a cluster space differs between
> replicasets, and identifiers in the events of cluster functions have to be
> forbidden.

Events not related to a space (for example, `box.on_commit`,
`box.before_commit`, `box.session.on_connect` or `box.ctl.on_election`) have
no kind, so both cluster functions and local triggers are attached to them. A
cluster function bound to such an event is executed on every occurrence of the
event on every node: `box.before_commit` and `box.on_commit` -- for every
transaction, both replicaset and cluster ones. Writes of such a trigger follow
the restriction on mixing cluster and replicaset objects (see [writes from
triggers](#writes-from-triggers)).

> Note: as now for persistent triggers, renaming a space does not change the
> event names in `trigger`. After renaming a cluster space, the user recreates
> the function with the new event name.

### Local triggers

Local triggers on cluster spaces are not needed: there is no use case for them
that a cluster trigger does not cover. Behaviour depending on the replicaset
(for example, an in-memory cache, notifications or metrics only on some
replicasets) is defined by a cluster trigger checking the replicaset name:

```lua
box.schema.func.create('dict_on_commit', {
    body = [[function(iterator)
        if box.info.replicaset.name ~= 'storage-eu' or box.info.ro then
            return
        end
        for _, old, new in iterator() do
            require('app.notify').send(old, new)
        end
    end]],
    trigger = 'box.on_commit.space.dict', -- dict is a global space
})
```

The trigger is executed on every node of `storage-eu`, so the notifications
are sent only from its master (`box.info.ro` is `false`), to not send them once
per node.

> Note: an in-memory state built by a trigger (for example, a cache) does not
> survive a restart, so the application restores it on start by scanning the
> space. When [joining a
> replicaset](cluster_replication.md#joining-a-replicaset), cluster triggers
> are already in effect while global spaces are filled, so the state is built
> as they are filled.

### The `trigger` module

Triggers set from Lua are registered in the `trigger` module by an event name
and a handler name, and persistent triggers are registered there too, under
the name of the function. The rules:

- A handler set from Lua (by `trigger.set()` or by methods of a space, such as
  `space:on_replace()`) is a local trigger: on an event of a cluster space it
  is not attached (see [binding triggers to
  spaces](#binding-triggers-to-spaces)). The call does not fail, so
  application code setting triggers on start keeps working, and the alert
  shows that the trigger does not work.
- The handler of a cluster function cannot be replaced or deleted through the
  `trigger` module: `trigger.set()` with the same event and handler name and
  `trigger.del()` fail. Otherwise a node could change a cluster trigger
  locally, and its behaviour would differ between nodes. A cluster trigger is
  changed only by DDL of the function on the chancellor. Creating a cluster
  function does not replace a local handler with its name on its event either:
  applying the creation fails (see [cluster functions](#cluster-functions)).
- `trigger.info()`, `trigger.pairs()` and `trigger.call()` work as now and
  include the handlers of cluster functions.

## Triggers of sharded spaces

A trigger of a sharded space is defined only by a cluster function: the
metadata of a sharded space is cluster metadata, so such a trigger is the same
on all shards (for example, for validation or for maintaining derived data). A
write to a shard is a replicaset transaction, so the trigger is executed on
the master of the replicaset when the write is executed and on its replicas
when it is applied, as now for replicaset spaces. A cluster trigger of a
sharded space can write to replicaset spaces (see [writes from
triggers](#writes-from-triggers)) and check the replicaset name, so local
triggers are not needed, as for global spaces. This way the behaviour of a
sharded space is defined in one place and does not change for the same keys
when a range moves to another replicaset.

> Note: on the upgrade from vshard (see "Upgrade from vshard" in
> [documents](13888-builtin-sharding.md#documents)) a replicaset space is
> turned into a sharded one, and its local triggers on storages (replicaset
> functions and triggers the application sets from Lua on start) have to be
> replaced by cluster functions before: the check before the `alter` requires
> that the space has no local triggers. A trigger set from Lua after the
> upgrade is not attached, and an alert is raised.

## Writes from triggers

The `before_replace`, `on_replace` and `before_commit` triggers are executed
inside the transaction, and their writes are a part of it. The `on_commit` and
`on_rollback` triggers cannot write, as now.

So writes from triggers follow the restriction on [mixing cluster and
replicaset
objects](cluster_replication.md#mixing-cluster-and-replicaset-objects):

- a trigger of a sharded space is executed in a replicaset transaction and can
  write to replicaset spaces, but not to global spaces. To move data from
  shards to a global space (for example, aggregates to a dictionary), the
  application executes a separate cluster journal transaction, for example
  through the chancellor;
- a trigger of a global space is executed in a cluster journal transaction and
  cannot write to shards and replicaset spaces.

A write of a trigger of a global space to another global space becomes a part
of the cluster journal transaction and gets into the WAL, and when this
transaction is applied on the other nodes, the trigger is executed again and
repeats the write. So such a trigger must be idempotent or not write when the
transaction is applied, like `before_replace` (see [determinism and
idempotency](#determinism-and-idempotency)).

## Privileges for triggers

Creating a trigger of a cluster space requires the same privileges as a
persistent trigger of a replicaset space: `create` on `function`. Like any
cluster objects, cluster functions can be created only by a cluster or a
built-in user (see "Authentication and privileges" in
[documents](13888-builtin-sharding.md#documents)). So the owner of a cluster
function with `setuid = true` is the same on all nodes, and its body is
executed with the owner's privileges on each of them.

As now on replicas, when a write is applied, a trigger without `setuid` is
executed with the privileges of the applier, that is, `admin`, and a function
with `setuid` with the privileges of its owner. Writes to cluster spaces are
applied on all nodes of the cluster (for sharded spaces, on the replicas of
the replicaset), so the privilege to create cluster functions in fact allows
executing code with `admin` privileges on all nodes of the cluster, and it has
to be granted with this in mind.

The privileges of the owner of a `setuid` cluster function are checked on
each node by its `_priv`, and a cluster user can also have replicaset grants
(see "Authentication and privileges" in
[documents](13888-builtin-sharding.md#documents)). So such a function has to
rely only on cluster grants to its owner: otherwise its privileges differ
between replicasets, and an access error when a cluster journal transaction is
applied stops cluster replication on the replicaset (see [errors applying
cluster journal
transactions](cluster_replication.md#errors-applying-cluster-journal-transactions)).

## Determinism and idempotency

The core does not require a trigger to be deterministic: it can depend on
time, random numbers, the replicaset name, replicaset spaces, versions of
modules on the node and so on (see the example in [local
triggers](#local-triggers)). But if such a trigger changes global spaces
differently on different nodes, their state diverges. For example, a
`before_replace` trigger that changes or drops the applied tuple on some node
makes the state of the global space on this node differ from the state on the
chancellor. The core does not check it. A later cluster journal transaction
that succeeded on the chancellor can fail on this node (for example, because
of a uniqueness violation), and then the replicaset or the replica stops (see
[errors applying cluster journal
transactions](cluster_replication.md#errors-applying-cluster-journal-transactions)).
It is the same as now with replication inside a replicaset: a
non-deterministic trigger on a replica makes it diverge from the master and
can stop replication.

Determinism is not enough for triggers changing data: the trigger is executed
twice for the same write. On the chancellor `before_replace` changes the
tuple, and the changed tuple gets into the WAL, and on the other nodes the
trigger is executed again when this write is applied. For example, a trigger
incrementing a counter in the tuple gives `counter + 1` on the chancellor and
`counter + 2` on the other nodes. So, as now with replication inside a
replicaset, a trigger changing data has to be idempotent or check that it is
executed when the write is applied rather than when it is originally
executed. When a cluster journal transaction is applied, both by the master
of a replicaset and by replicas, `box.session.type()` is `'applier'`, as now
on replicas.
