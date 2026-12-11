# Authentication and privileges

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md). For the common terms, such as the
> chancellery and the chancellor, see [terms](13888-builtin-sharding.md#terms).

## TL;DR

The document describes the model of users and privileges for cluster objects.
`_user` and `_priv` stay replicaset spaces, but, like `_space`, support cluster
journal transactions: cluster users and grants, the same on all nodes of the
cluster, are introduced next to replicaset users and grants. Cluster users get
identifiers from a separate default range `[2^30, 2^31)`, and the limit on the
number of users and roles `BOX_USER_MAX` is increased from 32 to 64. Grants to
built-in users and roles (for example, `public`) on cluster objects are cluster
ones. The `credentials` configuration section, as now, defines replicaset users,
and cluster users are defined in a separate `global_credentials` section applied
only by the chancellor, or through the API on the chancellor, and are changed
only there, including password changes. **The API semantics changes:**
`box.schema.user.create()` creates a cluster user by default, and a replicaset
user is created with `type = 'per_replicaset'` (the config module passes it
itself). Replicaset grants to cluster users (for example, on a replicaset
space) are defined in `credentials` by an entry with the `is_global: true`
flag, which does not create the user. Cluster users and grants
have their own origins (`global_config` for `global_credentials`,
`global_default` for the API), so applying `credentials` and the API for
replicaset users (`type = 'per_replicaset'`) does not affect them. There is no
separate conversion operation: a replicaset user is converted into a cluster one
through a cluster user with a temporary name, which gets its objects and
privileges by the new `box.schema.user.reown()` and
`box.schema.user.copy_grants()` API, then the replicaset user is dropped, and
the cluster one is renamed by the new `box.schema.user.rename()` API. Dropping
a cluster object referenced by local objects or grants of a replicaset can stop
cluster replication on this replicaset (a pre-check without guarantees is
possible).

## Goals

1. Introduce cluster users, roles and grants, the same on all nodes of the
   cluster. In new clusters of two or more replicasets it is preferable to
   make all users cluster ones: privileges on cluster objects are then the
   same on all nodes, and the privilege check by the router (see "Privileges
   for sharding" in [documents](13888-builtin-sharding.md#documents)) is
   precise.
2. Keep replicaset users, roles and grants with their current semantics:
   - After the upgrade, existing users, including the ones defined in the
     `credentials` section of the configuration, can stay replicaset users
     indefinitely and be converted into cluster ones gradually (see
     [converting a replicaset user into a cluster
     one](#converting-a-replicaset-user-into-a-cluster-one)).
   - In clusters without a chancellery (for example, a single instance or a
     single replicaset) there is no cluster journal, so the users of the
     configuration are defined and work the same way as now.
   - The semantics of `credentials` does not depend on the version of
     Tarantool: otherwise the upgrade would silently change the meaning of
     existing configurations, for example turn replicaset users into cluster
     ones.

   The exception is the default of the API, which creates cluster users (see
   [the API semantics change](#users-and-privileges)).
3. Allow granting replicaset grants to cluster users and roles (for example,
   on a replicaset space), including through the configuration. The
   chancellor cannot write such grants: the `object_id` of a replicaset object
   is different on each replicaset, so they are defined per replicaset (see
   [the `global_credentials` section](#the-global_credentials-section)).

Goal 3 may be needed because:

- The same user works both with cluster objects and with replicaset objects
  (for example, a replicaset space, an application function or a cache that
  each replicaset has its own). Otherwise a client needs two users with
  different credentials and two connections, and the password of the
  replicaset user is set and changed on each replicaset.
- Existing users can be converted into cluster ones keeping their grants on
  replicaset objects (see [converting a replicaset user into a cluster
  one](#converting-a-replicaset-user-into-a-cluster-one)), not only the ones
  that need only cluster grants.
- A second user for replicaset objects would take one more slot
  (`BOX_USER_MAX`, see [user identifiers](#user-identifiers)).

If goal 3 is rejected, a cluster user or role gets only cluster grants, and
granting it a replicaset grant (on a replicaset object or a replicaset role)
fails. It simplifies the design, first of all the configuration:

- The configuration sections become independent: `credentials` defines only
  replicaset users, `global_credentials` only cluster ones. The `is_global`
  flag in `credentials`, its validation rules, deferring grants until the user
  appears and revoking the grants of a cluster user with the `config` origin
  are not needed (see [the `global_credentials`
  section](#the-global_credentials-section)).
- Removing a cluster user from the configuration does not depend on the order
  of revoking its replicaset grants on the masters, and a two-step removal is
  not needed (see [dropping cluster objects and
  users](#dropping-cluster-objects-and-users)).
- The alternative with replicaset grants in `global_credentials` makes no
  sense (see [alternative: replicaset grants in
  `global_credentials`](#alternative-replicaset-grants-in-global_credentials)).

The cost is the conversion of a replicaset user into a cluster one (see
[converting a replicaset user into a cluster
one](#converting-a-replicaset-user-into-a-cluster-one)): X' cannot get the
replicaset grants of X at step 2. So only a user that needs only cluster
grants can be converted, and the others stay replicaset users ([goal
2](#goals) allows it), or their replicaset objects have to be made cluster
ones first.

## User-visible changes

- **Incompatible:** `box.schema.user.create()` and `box.schema.role.create()`
  create a cluster user (role) by default, and a replicaset one requires the
  `type = 'per_replicaset'` option. A call with `if_not_exists = true` for an
  existing replicaset user fails on the chancellor with `USER_EXISTS` (see
  [the API semantics change](#users-and-privileges)).
- New API: `box.schema.user.rename()` and `box.schema.role.rename()` (see
  [renaming users](#renaming-users)), `box.schema.user.reown()` and
  `box.schema.user.copy_grants()` (see [reowning objects and copying
  grants](#reowning-objects-and-copying-grants)), the `type`
  option of `box.schema.user.exists()` and `box.schema.role.exists()` (see
  [users and privileges](#users-and-privileges)).
- Configuration: the new `global_credentials` section and the `is_global` flag
  of `credentials` entries (see [the `global_credentials`
  section](#the-global_credentials-section)).
- New origins `global_config` and `global_default` in the options of `_user`
  and `_priv` rows (see [origins of users and
  grants](#origins-of-users-and-grants)).
- Up to 64 users and roles instead of 32, and `box.schema.downgrade()` refuses
  to run while there are more than 32 of them (see [user
  identifiers](#user-identifiers)).
- New errors:
  - a change of a cluster user or role not on the chancellor, including a user
    changing its own password (see [users and
    privileges](#users-and-privileges));
  - granting a grant of the wrong kind (see [cluster and replicaset
    grants](#cluster-and-replicaset-grants));
  - DDL on cluster objects and cluster grants by a replicaset user, and a
    replicaset user as the owner of a cluster object or the grantor of a
    cluster grant (see [owners and privilege
    checks](#owners-and-privilege-checks));
  - renaming a built-in user or role, or one with a configuration origin (see
    [renaming users](#renaming-users));
  - reowning the objects of a built-in user or role, or the cluster part of a
    replicaset one, or passing the cluster part to a replicaset user (see
    [reowning objects and copying
    grants](#reowning-objects-and-copying-grants)).
- The config module looks for the password of the `iproto.advertise.peer` and
  `iproto.advertise.sharding` URIs also in `global_credentials` (see [the
  `global_credentials` section](#the-global_credentials-section)).
- New alerts of the config module: the state of the cluster diverges from
  `global_credentials`, `security.auth_type` or
  `security.password_lifetime_days` differs from the one of the chancellor,
  and entries of `global_credentials` and `credentials` are not applied (see
  [the `global_credentials` section](#the-global_credentials-section)).

## Users and privileges

Users and privileges are organized the same way as the metadata of spaces: the
`_user` and `_priv` system spaces stay replicaset spaces, but, like in
`_space`, some of their rows are written by cluster journal transactions (see
[cluster journal
transactions](cluster_replication.md#cluster-journal-transactions)). So there
are two kinds of users and roles:

- *Cluster users* (and roles) are created, changed and dropped on the
  chancellor by a cluster journal transaction and get into `_user` of each
  replicaset through the cluster journal, so they are the same on all nodes of
  the cluster.
- *Replicaset users* (and roles) are the existing users, which are created and
  dropped by replicaset transactions. They include the users of the
  `credentials` section of the cluster configuration, which the config module
  applies on each node, as now.

> **The API semantics changes.** `box.schema.user.create()` and
> `box.schema.role.create()` create a cluster user (role) by default, and a
> replicaset user or role is created only with the new
> `type = 'per_replicaset'` option. It is an incompatible change: existing code
> creating users through the API (for example, an initialization script or an
> application role) fails in any cluster, including a single instance, until
> `type = 'per_replicaset'` is added to the call. In particular, a call with
> `if_not_exists = true` on the chancellor, when a replicaset user with the same
> name already exists, fails with `USER_EXISTS` instead of being a no-op (see
> [origins of users and grants](#origins-of-users-and-grants)).

```lua
-- On the chancellor.
box.schema.user.create('alice', {password = '...'})
box.schema.role.create('analyst')
box.schema.user.grant('alice', 'read', 'space', 'customers')  -- cluster space
box.schema.user.grant('alice', 'analyst')
-- On any node, including a cluster without a chancellery.
box.schema.user.create('bob', {password = '...', type = 'per_replicaset'})
```

The kind of a user or a role is set by the `type` option: `'global'` (the
default) is a cluster one, `'per_replicaset'` is a replicaset one. In a sharded
cluster users are usually cluster ones (see [goal 1](#goals)), and the default
matches it. The kind is stored in the options of the `_user` row, not in its
`type` field, which already exists and distinguishes users and roles (`'user'`
and `'role'`): the option of the API and the field have the same name but
different meanings. Only cluster users are marked there: a row without the mark
(except built-in ones) is a replicaset user or role, including all users created
before the upgrade (see [goal 2](#goals)). Creating a cluster user or role not
on the chancellor, including in a cluster without a chancellery, fails, so the
result of a call without the option does not depend on the node: it either
creates a cluster user or fails. The exception, as for the other cluster
objects, is a master detached from the chancellery (see [manual state
repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)).
The config module passes `type = 'per_replicaset'` itself when applying
`credentials`, so the semantics of the configuration does not change (see [goal
2](#goals)).

> Note: the default differs from spaces: `box.schema.space.create()` without
> `type` creates a replicaset space (see [API](cluster_replication.md#api)). The
> `'global'` value is the same as for spaces, but the replicaset value is not
> named `'local'`: "local" already means a space that is not replicated at all
> (`is_local`), while a replicaset user is replicated inside the replicaset.

The `type` option is set only on creation: the other functions (`drop()`,
`grant()`, `revoke()`, `passwd()`, `rename()` and so on) find the kind by the
existing user or role. The kind can be checked by the `type` option of
`box.schema.user.exists()` and `box.schema.role.exists()`, like the origin is
checked now by the `_origin` option: `exists(name, {type = 'global'})` returns
`true` only for a cluster user (role), `exists(name, {type = 'per_replicaset'})`
only for a replicaset user (role), and both return `false` for a built-in one.
It is needed by tools and scripts that work with both kinds, for example by `tt`
checking the users during the [conversion of a replicaset user into a cluster
one](#converting-a-replicaset-user-into-a-cluster-one). The output of
`box.schema.user.info()` does not change.

Like the creation, a change of the `_user` row of a cluster user or role is
done only on the chancellor by a cluster journal transaction: a password
change, a rename and a drop. A local change on the other replicasets is not
possible and fails, including a user changing its own password
(`box.schema.user.passwd(password)`) on the node it is connected to:
otherwise the row would diverge between replicasets. The exception is the
same: a master detached from the chancellery. Replicaset grants to a cluster
user are `_priv` rows of a replicaset, and they are granted locally (see
[cluster and replicaset grants](#cluster-and-replicaset-grants)).

For defining cluster users in the configuration, see
[configuration](#configuration).

Built-in users and roles (`guest`, `admin`, `public`, `replication`, `super`)
are created on the bootstrap of each replicaset with the same identifiers and
cannot be dropped, so both cluster and replicaset transactions can reference
them. The grants that `box.schema.user.create()` now gives to a new user by
default are cluster ones for a cluster user (see [cluster and replicaset
grants](#cluster-and-replicaset-grants)) and are written by the same cluster
journal transaction.

### Alternative: replicaset users by default

An option keeping the current default was considered: by default a
replicaset user or role is created, and a cluster one only with an explicit
`type = 'global'`, like for spaces. The API stays compatible then.

The option is not accepted: in a sharded cluster users are usually cluster
ones, and the default is confusing. A user created on the chancellor without
`type = 'global'` exists only on the chancellery, and the mistake is found
later, when a client cannot authenticate on another replicaset.

### User identifiers

The identifier of a cluster user or role is the same on all replicasets and,
like for cluster spaces (see
[identifiers](cluster_replication.md#identifiers)), is allocated from a
separate default range.

`BOX_USER_MAX` limits not the identifiers but the number of users and roles
existing at the same time: each of them takes a slot (auth token) in memory,
and the access rights of each object are an array indexed by the slot. The
identifier (`uid`) itself is `uint32` and is not related to slots. Now
`box.schema.user.create()` chooses the maximal used identifier plus one, and
the built-in `super` role has `uid = 31`, so replicaset users get identifiers
starting from 32. So the range for cluster users is chosen far from the
identifiers growing for replicaset users:

- `[0, 2^30)` -- built-in users and roles and replicaset users by default;
- `[2^30, 2^31)` -- cluster users and roles by default.

The chancellor creating a cluster user chooses the minimal identifier from
`[2^30, 2^31)` that is not used in `_user` on the chancellery. An
automatically chosen identifier of a replicaset user or role is the maximal
used identifier below `2^30` plus one: otherwise after the first cluster user
is created, replicaset users and roles would get identifiers from the cluster
range.

> Like for spaces, it is a *default* range: identifiers from the cluster range
> are not prohibited for replicaset users, and on existing instances such
> users can already exist and need no special handling on the upgrade. So the
> allocation does not guarantee that the identifier is free on the other
> replicasets (see clashes below).

For cluster users to have enough slots, `BOX_USER_MAX` is increased from 32 to
64. A slot is stored in `uint8_t`, so 64 slots fit it. A privilege check still
indexes an array by the slot, so the hot path does not change. Slots are not
persisted, so the format of snapshots and xlog files does not change, but the
access arrays grow (see the note below).

> A note about memory: access rights are stored in each space, function and
> sequence as a `struct access access[BOX_USER_MAX]` array (4 bytes per
> element). Increasing it to 64 adds 128 bytes to each such object: for
> example, about 1.25 MB per 10 000 spaces. The other arrays of size
> `BOX_USER_MAX` (`universe`, the user cache, privileges on object types)
> exist in a single instance, and their growth is negligible.

An old version cannot recover from a snapshot with more than 32 users and
roles (the `ER_USER_MAX` error), so `box.schema.downgrade()` refuses to run
while there are more than 32 of them (see [upgrade and
downgrade](cluster_replication.md#upgrade-and-downgrade)). For the same reason
a replica of an old version stops replication on the 33rd user, so creating
more than 32 replicaset users is possible only after the upgrade of the whole
replicaset, and cluster ones only after the upgrade of all replicasets of the
cluster: cluster users take slots on each of them.

A clash of an identifier or a name (the replicaset already has a replicaset
user with this identifier or name) on the chancellery is a regular creation
error, and on the other replicasets, like for spaces, it leads to a failure of
cluster replication on this replicaset (see [restriction
(3)](cluster_replication.md#restrictions)). The same happens if the
replicaset has no free slot (`BOX_USER_MAX = 64`, including built-in ones):
cluster users take slots on each replicaset.

### Cluster and replicaset grants

A grant (a `_priv` row) is a cluster or a replicaset one depending on the
grantee and the object. The primary key of `_priv` stays the same --
(`grantee`, `object_type`, `object_id`), so a cluster and a replicaset grant
cannot have the same key: for each grantee and object the kind of the grant is
defined uniquely. Granting a grant that must be a cluster one by a replicaset
transaction (and vice versa) fails for any grantee, including a built-in one:
for example, a replicaset grant of `public` on a cluster space on any
replicaset. Cluster grants are granted and revoked on the chancellor by a
cluster journal transaction, replicaset ones by a replicaset transaction, as
now. The exception, as for the other cluster objects, is a master detached
from the chancellery (see [manual state
repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)).

The kind of a grant depending on the object and the grantee, where C is a
cluster grant and R is a replicaset one:

| Object | Cluster user or role | Built-in user or role | Replicaset user or role |
| --- | --- | --- | --- |
| cluster space / cluster function / cluster role / cluster user / colocation group (see "Privileges for sharding" in [documents](13888-builtin-sharding.md#documents)) | C | C | R |
| replicaset space / function / sequence / role / user | R | R | R |
| built-in role | C | R | R |
| `universe` / all objects of a type (`''`, including `sharded_space`) / a name in `lua_call`, `lua_eval`, `sql` | C | R | R |

A grant of a built-in role to a cluster user is a cluster one: the role is the
same object with the same identifier on each replicaset, so the chancellor can
write the grant, and the cluster user gets the same privileges everywhere.

Built-in users and roles exist on each replicaset, and the `public` role is
granted to each user, including `guest`. So a grant of `public` or `guest` on
a cluster object means access to it for all users, and it must work the same
way on all nodes: otherwise, for example, the visibility of a cluster space for
all users would differ between replicasets.

```lua
-- On the chancellor: a cluster grant, all users of all replicasets can read.
box.schema.role.grant('public', 'read', 'space', 'customers')
```

The other grants to built-in users and roles (on `universe`, `lua_call`,
`lua_eval`, `sql`, on all objects of a type and on replicaset objects) cannot
be cluster ones: such grants are already created on the bootstrap and the
schema upgrade of each replicaset (for example, `universe` of `admin`, `super`
and `replication`, reading system views by `public`), and a cluster grant with
the same `_priv` key would require changing them on all existing replicasets.

By the table, a grant to a cluster user on `universe` is a cluster one, so
`box.schema.user.enable()` and `box.schema.user.disable()`, which grant and
revoke the `session` and `usage` privileges on `universe`, run for a cluster
user only on the chancellor and affect all replicasets: there is no regular
way to block a cluster user on one replicaset. It is possible only on a master
detached from the chancellery (see [manual state
repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)):
the revoke is a local change of a cluster grant, after which the state of the
replicaset diverges from the cluster journal, and later cluster journal
transactions with this grant can lift the block or fail. The operator is
responsible for it.

### Dropping cluster objects and users

A cluster object (a space, a function, a role, a user) is dropped on the
chancellor the same way as a replicaset object is dropped now through
`box.schema.*.drop()`: the same references to the object are removed
automatically in the same cluster journal transaction, and the same references
block the drop. For example, `box.schema.space.drop()` revokes the grants on
the space, and `box.schema.user.drop()` drops the objects owned by the user
(spaces together with their data), the grants to it and the grants of its role
to others, but fails if the user is the grantor of grants to other users.
The transaction affects only cluster references (cluster grants and cluster
objects), which are the same on all nodes, so the result on the chancellor
does not depend on the replicaset.

> Note: the consequences of dropping a cluster user are wider than for a
> replicaset user. If it owns a global space, the space is dropped together
> with its data on all replicasets of the cluster, not on one. To keep the
> objects, they are passed to another user first (see [reowning objects and
> copying grants](#reowning-objects-and-copying-grants)).

The difference from dropping a replicaset object is in local references to the
cluster object: a replicaset grant on the cluster object or to the cluster
user, a replicaset grant issued by the cluster user, a replicaset object owned
by it. The cluster journal transaction does not touch them. If the
chancellery has such references, the drop fails with a regular error returned
to the client. If another replicaset has them, applying the drop there fails,
and cluster replication on it stops (see [errors applying cluster journal
transactions](cluster_replication.md#errors-applying-cluster-journal-transactions)).
It is acceptable by [restriction (3)](cluster_replication.md#restrictions).
The operator removes the local references on the master of this replicaset
(revokes the grants, including by removing them from the configuration, drops
the objects or changes their owner, see [reowning objects and copying
grants](#reowning-objects-and-copying-grants)), and then the master retries
applying the transaction.

Local references also include replicaset grants to a cluster user from
`credentials` (for example, on a replicaset space, see [the
`global_credentials` section](#the-global_credentials-section)). The
validation does not allow an entry with `is_global: true` without the user in
`global_credentials`, so the entry is removed from the configuration together
with the user or earlier. If together, the chancellor drops the user by a
cluster journal transaction, and the master of each replicaset revokes the
grants when applying the same configuration, and the order of these events is
not defined. If the drop comes to a replicaset before the revoke, cluster
replication on it stops until the revoke: the revoke is a local commit to
`_priv`, after which the master retries applying right away.

> Note: to avoid such a stop, it is recommended to remove a cluster user or
> role from the configuration in two steps: first remove its entry with
> `is_global: true` from `credentials` and wait for the grants to be revoked
> on the masters of all replicasets (for example, `tt` checks `_priv`), then
> remove the user itself. It is the same order as for retiring a cluster user
> (see [reowning objects and copying
> grants](#reowning-objects-and-copying-grants)).

Before dropping a cluster object (and for a user also before creating and
renaming it) the chancellor can do a pre-check: ask the masters of all
replicasets that they have no local references to the object (for creating
and renaming a user, that there is no user with this name or identifier and
there is a free slot). Such a check covers most practical cases, but
guarantees nothing: a local grant can be issued right after the check, and a
lagging replicaset can get the transaction later.

### Renaming users

Now there is no API for renaming a user or a role: the name is changed only by
a direct update of `_user`. `box.schema.user.rename(name, new_name)` and
`box.schema.role.rename(name, new_name)` are introduced, which update the name
in the `_user` row. Grants, owners of objects and sessions reference the
`uid`, so the rename does not affect them. The API is needed for [converting a
replicaset user into a cluster
one](#converting-a-replicaset-user-into-a-cluster-one), where the cluster user
with a temporary name gets the name of the replicaset user.

```lua
-- On the chancellor: renames a cluster user on all replicasets.
box.schema.user.rename('alice_global', 'alice')
```

- A replicaset user or role is renamed by a replicaset transaction, a cluster
  one on the chancellor by a cluster journal transaction (see [users and
  privileges](#users-and-privileges)). A taken new name on the chancellery is
  a regular `USER_EXISTS` (`ROLE_EXISTS`) error, and on the other replicasets
  it is a name clash, like on creation (see [user
  identifiers](#user-identifiers)).
- `box.schema.user.rename()` for a role (and vice versa) fails, like the other
  functions of `box.schema.user`.
- Built-in users and roles cannot be renamed, like they cannot be dropped:
  their names are the same on all replicasets, and the configuration
  references them.
- A user or a role with a configuration origin (`config` or `global_config`)
  cannot be renamed: the config module would not find it in the configuration
  under the new name and would drop it together with the objects it owns, and
  would create it again under the old one.

### Reowning objects and copying grants

Now there is no API to change the owner of an object or the grantor of a
grant: it is done only by direct updates of the system spaces. It is needed to
hand over the objects of a user before dropping it, because
`box.schema.user.drop()` drops the objects of the user together with their
data: for [converting a replicaset user into a cluster
one](#converting-a-replicaset-user-into-a-cluster-one) and for retiring a
cluster user, whose drop removes its global spaces with the data on all
replicasets (see [dropping cluster objects and
users](#dropping-cluster-objects-and-users)). Two functions are introduced:

- `box.schema.user.reown(name, new_name, opts)` makes the user or role
  `new_name` the owner of the objects owned by `name` (spaces, functions,
  sequences, collations, users and roles) and the grantor of the grants issued
  by `name`.
- `box.schema.user.copy_grants(name, new_name, opts)` grants `new_name` the
  same privileges and roles that `name` has.

A cluster user can have objects and grants of both kinds: cluster ones and,
on each replicaset, replicaset ones (for example, a replicaset space it
created). A transaction cannot write both kinds (see [mixing cluster and
replicaset objects](cluster_replication.md#mixing-cluster-and-replicaset-objects)),
so each call handles one part, chosen by the `type` option, like
in `box.schema.user.create()`:

- `type = 'global'` (the default) -- the cluster part: cluster objects owned
  by `name`, cluster grants issued by it and cluster grants to it. The call is
  done on the chancellor by a cluster journal transaction, and `name` must be
  a cluster user or role: a replicaset one has no cluster part, and the call
  fails.
- `type = 'per_replicaset'` -- the replicaset part: replicaset objects and
  grants of the current replicaset. The call is done on its master by a
  replicaset transaction, and `name` can be of any kind. A cluster `name` or
  `new_name` must have already appeared on the replicaset through the cluster
  journal, otherwise the call fails as for an unknown user.

The result does not depend on the node, as for `box.schema.user.create()`:
the call either changes the chosen part or fails. A full handover of a cluster
user is a call without the option on the chancellor and a call with
`type = 'per_replicaset'` on the master of each replicaset, including the
chancellery. A replicaset user needs only the second one.

```lua
-- On the chancellor: pass the cluster objects and grants of the cluster
-- user 'bob' to the cluster user 'carol'.
box.schema.user.reown('bob', 'carol')
box.schema.user.copy_grants('bob', 'carol')
-- On the master of each replicaset: the same for the replicaset part.
box.schema.user.reown('bob', 'carol', {type = 'per_replicaset'})
box.schema.user.copy_grants('bob', 'carol', {type = 'per_replicaset'})
```

The rules:

- The new owner and grantor follow [owners and privilege
  checks](#owners-and-privilege-checks): the cluster part can be passed only
  to a cluster or a built-in user or role, otherwise the call fails.
- `name` cannot be a built-in user or role: for example, `admin` owns system
  spaces and functions, which must not be passed to another user.
- `reown()` passes only the objects that exist at the time of the call. While
  `name` can create objects, its clients can create new ones right after the
  call, and they are owned by `name`. So the privileges to create objects are
  revoked from `name` before the call, in the part being passed (see, for
  example, step 2 of the [conversion of a replicaset user into a cluster
  one](#converting-a-replicaset-user-into-a-cluster-one)).
- `copy_grants()` copies a grant of the chosen part only if the copy to
  `new_name` is of the same kind (see [cluster and replicaset
  grants](#cluster-and-replicaset-grants)). For example, with
  `type = 'per_replicaset'` and a cluster `new_name`, the grants on
  `universe`, on all objects of a type, on names in `lua_call`, `lua_eval` and
  `sql`, on cluster objects and of built-in roles are cluster ones for
  `new_name`, and a replicaset transaction cannot write them. Such grants are
  not copied, and the function returns them in the format of
  `box.schema.user.info()`, so that the caller grants them where they belong.
  The copies get the API origin of their kind: `global_default` for cluster
  grants, `''` for replicaset ones (see [origins of users and
  grants](#origins-of-users-and-grants)).
- Both functions require the same privileges as changing the owner and the
  grantor directly (in practice `admin`). The exception for the cluster part,
  as for the other cluster objects, is a master detached from the chancellery
  (see [manual state
  repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)).
- Reowning a function with `setuid = true` changes the privileges it runs
  with: it runs with the privileges of the new owner, for a cluster function
  on all nodes.

A cluster user `bob` is retired in this order:

1. The grants of `bob` are copied to `carol` by `copy_grants()` in both
   parts: on the chancellor and on the master of each replicaset, including
   the chancellery.
2. The privileges to create objects are revoked from `bob` in both parts. The
   grants are copied before this, so `carol` keeps them.
3. The objects of `bob` are passed to `carol` by `reown()` in both parts.
4. The replicaset grants to `bob` are revoked on the master of each
   replicaset: through the API or by removing the entry of `bob` with
   `is_global: true` from `credentials`.
5. `bob` is dropped on the chancellor (or removed from `global_credentials`)
   after steps 3 and 4 are done on all replicasets.

> Steps 3 and 4 have to be finished on all replicasets, not only on the
> chancellery. If the chancellery still has local references to `bob`, the
> drop fails on the chancellor with a regular error and does not get into the
> cluster journal. If the chancellery has none, but another replicaset still
> has them, the drop succeeds on the chancellor, and applying it on that
> replicaset fails and stops its cluster replication until the references are
> removed (see [dropping cluster objects and
> users](#dropping-cluster-objects-and-users)).

### Owners and privilege checks

Owners, grantors and privilege checks work the same way as now: the grantor of
a grant and, by default, the owner of an object is the effective user
(`box.session.euid()`) that executed the operation (the owner can be set
explicitly, for example by the `user` option of `box.schema.space.create()`),
and privileges are checked on the node executing the transaction. For a
cluster journal transaction it is the chancellor, and on the other replicasets
it is applied on behalf of `admin`, as the applier does. Privileges to read
cluster spaces and to write to shards are checked on the node executing the
request, by its `_priv`.

The new thing is a restriction: only a cluster or a built-in user (in practice
`admin`) can execute DDL on cluster objects (create, change and drop their
metadata, including cluster users) and grant and revoke cluster grants.
Writing data to global spaces is not restricted and is checked by regular
grants (see the note below). For a replicaset user such operations fail with
an access error on the chancellor: its `uid` means nothing on the other
replicasets. The restriction also works on a master detached from the
chancellery (see [manual state
repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)):
the operator repairs cluster objects on behalf of `admin`.

Besides, only a cluster or a built-in user can be the owner of a cluster
object and the grantor of a cluster grant: the restriction on the executing
user does not guarantee it, because the owner and the grantor can be set
explicitly. A replicaset user set explicitly (for example, by the `user`
option of `box.schema.space.create()` or by a direct write to `_space`,
`_func` and `_priv`, including on an owner change) leads to an error. So the
owner of a cluster object and the grantor of a cluster grant are the same on
all replicasets, and, for example, a cluster function with `setuid = true`
runs with the privileges of its owner on all nodes (see "Triggers of cluster
spaces" in [documents](13888-builtin-sharding.md#documents)).

```lua
-- On the chancellor, as a replicaset user: fails with an access error.
box.schema.space.create('t', {type = 'global'})
```

> Note: privileges to write to global spaces are checked by `_priv` of the
> chancellor, including by replicaset grants of the chancellery. So a
> replicaset user of the chancellery with the needed replicaset grants (for
> example, on `universe`) can write to global spaces on all replicasets, though
> DDL on cluster objects and cluster grants are not available to it.
> Privileges of replicaset users of the chancellery have to be granted with
> this in mind.

### Configuration

#### Origins of users and grants

Users, roles and grants store origins (`origins` in the options of `_user` and
`_priv`): a user or a grant is dropped completely only when it has no origins
left. Now there are two origins: `config` (the `credentials` section) and `''`
(the API). The config module on each node owns everything with the `config`
origin: it drops users and roles that are no longer in `credentials` and
revokes grants that are not there, including the ones of built-in users and
roles. It also warns about users with the `''` origin as not described in the
configuration.

Two separate origins are introduced for cluster objects:

- `global_config` -- the [`global_credentials`](#the-global_credentials-section)
  section;
- `global_default` -- the API for cluster users, roles and grants (on the
  chancellor).

If `global_credentials` and the API for cluster objects used `config` and `''`,
applying `credentials` on each node would drop cluster users and roles from
`global_credentials` and revoke their grants (including the grants of a built-in
role defined in both sections), and the warning would be issued on each
replicaset about each cluster user created through the API. With separate
origins, applying `credentials` and the API for replicaset users
(`type = 'per_replicaset'`) work only with `config` and `''`, as now, and
applying `global_credentials` and the API for cluster objects only with
`global_config` and `global_default`.

Origins are a part of the `_user` and `_priv` rows, so for a cluster user,
role or grant they are changed only on the chancellor by a cluster journal
transaction, including adding an origin to an existing cluster user.
Replicaset grants to cluster users are defined in `credentials` and get the
`config` origin, as now (see the rules of [the `global_credentials`
section](#the-global_credentials-section)).

The warning about cluster users with the `global_default` origin not described
in `global_credentials` is issued by the chancellor.

Now `box.schema.user.create()` and `box.schema.role.create()` with an origin
that the existing user or role does not have do not fail but add the origin. The
origin is added only if the existing user or role is of the same kind, cluster
or replicaset, as the request: the API with `type = 'per_replicaset'` uses the
`''` origin, the API without it `global_default`, `credentials` `config`,
`global_credentials` `global_config`. Otherwise the creation fails with
`USER_EXISTS` (`ROLE_EXISTS`), as now without an origin. The exception is
built-in users and roles: they are neither cluster nor replicaset ones, exist on
each replicaset and get origins of both kinds (`config` from `credentials`,
`global_config` from `global_credentials`). So, for example, a cluster user does
not get the `config` origin from `credentials`: an entry with the
`is_global: true` flag defines only replicaset grants, and an entry without it
is not applied (see the rules of [the `global_credentials`
section](#the-global_credentials-section)). A replicaset user does not become a
cluster one (see [alternative: extending the
origins](#alternative-extending-the-origins)).

#### The `global_credentials` section

Cluster users and roles are defined in a separate `global_credentials`
configuration section with the same schema as `credentials` (`users`, `roles`,
`privileges`). The name of the section says explicitly how it is applied: it
is the same for the whole cluster, and all its entries (users, roles and
cluster grants) are written only by the chancellor by cluster journal
transactions. The `credentials` section defines replicaset users with the
current semantics in all versions, and also replicaset grants to cluster users
(see the rules below). Cluster users can also be created through the API on
the chancellor (see [users and privileges](#users-and-privileges) and
[origins of users and grants](#origins-of-users-and-grants)).

```yaml
global_credentials:                # applied by the chancellor, cluster-wide
  users:
    alice:                         # cluster user
      password: ...
      privileges:
      - permissions: [read]
        spaces: [customers]        # cluster space: cluster grant
      - permissions: [execute]
        lua_call: [app.report]     # not tied to a replicaset: cluster grant
    guest:
      privileges:
      - permissions: [read]
        spaces: [catalog]          # built-in user, cluster space: cluster grant
  roles:
    analyst: {}                    # cluster role
credentials:                       # replicaset users, as now
  users:
    replicator:
      password: ...
      roles: [replication]
    alice:                         # cluster user: replicaset grants only
      is_global: true
      privileges:
      - permissions: [read]
        spaces: [audit_log]        # replicaset space: replicaset grant
```

The goals are met this way:

1. Existing configurations have no `global_credentials`, so their users stay
   replicaset users ([goal 2](#goals)). Users can be converted into cluster
   ones one by one (see [converting a replicaset user into a cluster
   one](#converting-a-replicaset-user-into-a-cluster-one)): the entry is
   removed from `credentials` at step 3 of the conversion and added to
   `global_credentials` at step 5, and the replicaset grants return to
   `credentials` as an entry with the `is_global: true` flag. Simply moving an
   entry between the sections does not convert the user.
2. In a cluster without a chancellery `credentials` works as now ([goal
   2](#goals)), and a non-empty `global_credentials` section is rejected:
   there is no cluster journal through which its users could appear.
3. New clusters of two or more replicasets define users, including
   infrastructure ones (`iproto.advertise.peer`, the sharding user and so on),
   in `global_credentials` ([goal 1](#goals)).
4. Replicaset grants to cluster users are defined in `credentials` by an entry
   with the `is_global: true` flag ([goal 3](#goals)).

The rules:

- The `global_credentials` section is set only on the global level of the
  configuration, and the validation rejects it on the group, replicaset and
  instance levels. So each cluster user has a single definition without merge
  rules.
- Users, roles and cluster grants from `global_credentials` are written only
  by the chancellor (the exception is a master detached from the chancellery,
  see [manual state
  repair](cluster_replication.md#manual-state-repair-detaching-from-the-chancellery)).
  On the other nodes the config module does not write them: it waits for them
  to appear through the cluster journal and raises an alert while the state of
  the cluster diverges from the configuration.
- Only cluster grants are defined in `global_credentials`. A grant from it on
  a replicaset object (see [cluster and replicaset
  grants](#cluster-and-replicaset-grants)) is not applied, and the chancellor
  raises an alert: the kind of the object (for example, of a space) is known
  only when it is applied. A grant on a cluster object that is not created yet
  is deferred by the chancellor until the object appears by the existing
  mechanism (`on_replace` triggers on `_space`, `_func`, `_sequence`).
- Replicaset grants to cluster users and roles (for example, on a replicaset
  space, [goal 3](#goals)) are defined in `credentials` by an entry with the
  `is_global: true` flag in `credentials.users` (`credentials.roles`). Such an
  entry defines only the grants of the cluster user (role) with this name
  (`privileges` and `roles`) and does not create or drop it, unlike
  `box.schema.user.create()` without the `type` option, which
  creates a cluster user. The validation requires the name to be described in
  `global_credentials.users` (`global_credentials.roles`) and rejects `password`
  in such an entry, so the password of each user is set by a single section. An
  entry without the flag, as now, defines a replicaset user, and the validation
  rejects it if the name is described in `global_credentials`. The flag is
  explicit and is not derived from the name being in `global_credentials`:
  otherwise removing a user from `global_credentials` without removing the entry
  from `credentials` would silently turn it into a replicaset user, and after
  the cluster user is dropped the masters would create a replicaset user with
  the same name. With the flag such a configuration is rejected by the
  validation.

  The master of each replicaset writes these grants with the `config` origin,
  as now, and defers them until the user comes through the cluster journal
  (now the config module defers grants only until their objects appear, not
  their grantees). When the entry is removed from `credentials`, the config
  module revokes the grants with the `config` origin from the cluster user
  (now such grants are revoked only together with a replicaset user). Since
  `credentials` can be set on any level of the configuration, a grant on an
  object that exists only on some replicasets is set only for them.
- A cluster grant in `credentials` (for example, a grant of `public` on a
  cluster space, or, in an entry with `is_global: true`, a grant on a cluster
  space, a cluster or a built-in role in `roles`) is not applied, and the
  config module raises an alert: the kind of the object is known only when it
  is applied.
- A user name of one section cannot match a role name of the other: users and
  roles share a namespace in `_user`, and the validation rejects such a match.
  If a name from `credentials` is taken by a cluster user or role created
  through the API and not described in `global_credentials`, the entry is not
  applied (see [origins of users and grants](#origins-of-users-and-grants)),
  and the config module raises an alert. An entry with `is_global: true` for
  it is rejected by the validation, and replicaset grants to such a user are
  granted through the API, as now.
- Built-in users and roles cannot be created or dropped in either section.
  Their grants are split the same way as for cluster ones: cluster grants are
  defined in `global_credentials`, replicaset ones in `credentials`, with
  different origins (see [origins of users and
  grants](#origins-of-users-and-grants)). An entry of a built-in user or role
  in `credentials` is defined without the `is_global` flag, as now: built-in
  ones are not cluster ones, and the validation rejects the flag for them.

  The password of a built-in user is set in one of the sections. A password
  from `global_credentials` (for example, of `admin`) is written by a cluster
  journal transaction that updates only the `auth` field of the `_user` row of
  the built-in user on all replicasets and adds the `global_config` origin to
  it: applying such a transaction is allowed, since built-in users exist on
  each replicaset with the same identifiers. By this origin the snapshot on
  [joining a replicaset](cluster_replication.md#joining-a-replicaset) includes
  the password of the built-in user, though the user itself is not a cluster
  object. When the password is removed from `global_credentials`, the
  chancellor removes the origin the same way, and the password stays the same.
  A local password change is allowed, as now; a divergence from the
  configuration is handled as for the other entries of `global_credentials`.
- Grants to replicaset users from `credentials`, including on cluster objects
  and cluster roles, stay replicaset ones, as now: for example, for the
  sharding user before its conversion (see "Privileges for sharding" in
  [documents](13888-builtin-sharding.md#documents)). The cost is that
  privileges on cluster objects can differ between replicasets if their
  configurations differ, and the privilege check by the router is precise only
  for cluster users.
- The cluster user of `iproto.advertise.peer` appears on a replicaset the same
  way as a user from `credentials` does now (see [cluster
  initialization](cluster_replication.md#cluster-initialization) and [joining
  a replicaset](cluster_replication.md#joining-a-replicaset)), so the
  bootstrap of a replicaset depends on the availability of the chancellery,
  and `replication.synchro_quorum` must not be set to a number greater than 1
  on the bootstrap. The same applies to a built-in user of
  `iproto.advertise.peer` whose password is set in `global_credentials`: on a
  new replicaset the password appears only after the join.

  The config module looks for the password for the `iproto.advertise.peer`
  (and `iproto.advertise.sharding`) URI also in `global_credentials` (now only
  in `credentials`).
- The password hash from `global_credentials` (of a cluster or a built-in
  user) is computed on the chancellor by its `security.auth_type`. If another
  replicaset has a different `security.auth_type`, clients with the default
  authentication method (the server reports it in the greeting) cannot
  authenticate there as this user: the server rejects a request whose method
  differs from the method of the stored password. On such a replicaset the
  config module raises an alert.
- The password policy (Tarantool Enterprise) of a cluster user is the policy
  of the chancellor, since the password is changed only there. The password
  requirements (`security.password_min_length`, `security.password_enforce_*`)
  and the password history (`security.password_history_length`) are checked on
  a password change by the settings of the chancellor, and the history and the
  time of the password change are stored in the `_user` row, which is the same
  on all replicasets. The password lifetime (`security.password_lifetime_days`)
  is checked on authentication on each node by its own setting, so with
  different settings a password can expire on one replicaset and stay valid on
  another. If the setting differs from the one of the chancellor, the config
  module raises an alert, as for `security.auth_type`. Counters of failed
  authentication attempts (`security.auth_retries`) are stored in the memory of
  each instance, as now.

#### Alternative: replicaset grants in `global_credentials`

An option was considered in which replicaset grants to cluster users ([goal
3](#goals)) are defined in `global_credentials` together with cluster ones:
cluster grants are written by the chancellor, and replicaset ones by the
master of each replicaset with the `global_config` origin. Then a cluster user
has a single definition in a single section, and an entry with the
`is_global: true` flag in `credentials` is not needed.

The option is not accepted:

- The global section would contain not only cluster entries: replicaset grants
  are written by each master, and their `_priv` rows differ between
  replicasets (the `object_id` of a replicaset object). It is hard to explain
  why a `global_*` section has local grants, and the `global_config` origin
  would be also on rows that the chancellor does not write.
- The kind of a grant depends on the kind of the object, which is known only
  when it is applied, so the entries of one `privileges` list would be split
  between the chancellor and the masters.
- `global_credentials` is set only on the global level, so a grant on an
  object that exists only on some replicasets would be deferred forever with an
  alert on the others.

The undefined order of dropping a cluster user and revoking its replicaset
grants (see [dropping cluster objects and
users](#dropping-cluster-objects-and-users)) exists in both options.

### Converting a replicaset user into a cluster one

Existing users are replicaset users, and to move to cluster ones (goals 1 and
2, see [goals](#goals)) they have to be converted into cluster ones. There is
no separate conversion operation in the core: a cluster user needs an
identifier from the cluster range, the same on all replicasets, so the `uid`
of the user changes anyway.

Simply dropping a replicaset user and creating a cluster one with the same
name is not possible: `box.schema.user.drop()` drops together with the user
the spaces with data, functions and sequences it owns. So the conversion is
done through a cluster user with a temporary name, which first gets the
objects and privileges.

The order of converting a user X through a temporary name X' (for example,
`X_global`):

1. A cluster user X' is created on the chancellor with cluster grants: on
   cluster objects, on objects not tied to a replicaset and built-in roles.
   The password and the set of grants of X' are chosen by the operator (how to
   choose them is out of scope of this document). The name of X' is also
   chosen by the operator, who is responsible for it being free on all
   replicasets: then there is no clash and no stop of cluster replication,
   otherwise the replicasets where the name is taken stop on the name clash.
2. On the master of each replicaset, including the chancellery, after X' has
   appeared there through the cluster journal, X' gets the replicaset grants
   of X by `box.schema.user.copy_grants()` with `type = 'per_replicaset'`
   (see [reowning objects and copying
   grants](#reowning-objects-and-copying-grants)). The grants that
   `copy_grants()` does not copy are cluster ones for X' and are granted at
   step 1. Then the privileges to create objects are revoked from X (`create`
   on `space`, `function` and `sequence`, including through `universe`, see
   the rules of [reowning objects and copying
   grants](#reowning-objects-and-copying-grants)): otherwise step 3 would drop
   the objects created after this step together with the data. The
   privilege is revoked wherever it comes from: if X gets it through a role
   (for example, `super`), the role is revoked from X, and X gets a role with
   the same privileges except `create` instead. The grants are copied before
   this, so X' does not get this role. If the privileges of X are defined in
   `credentials`, the entry of X in the configuration is changed the same way
   (for example, the `super` role is replaced): otherwise the config module
   would grant them again on the next configuration apply, since it grants all
   privileges from the configuration that are not in the database. Finally,
   the objects of X are passed to X' by `box.schema.user.reown()` with
   `type = 'per_replicaset'`: after the revoke X cannot create new ones.
3. The replicaset user X is dropped on each replicaset. After step 2 X owns
   nothing and cannot create objects, so the drop does not affect data. If
   X is defined in `credentials`, it is removed from the configuration, and
   the config module drops it itself (see [origins of users and
   grants](#origins-of-users-and-grants)); if X also has the API origin, it is
   also dropped through the API. If X is defined on the global level of the
   configuration, its change drops X on all replicasets at once: step 2 must
   be done on all replicasets before this change.
4. X' is renamed to X on the chancellor (`box.schema.user.rename()`, see
   [renaming users](#renaming-users)). If some replicaset still has the
   replicaset user X, applying the rename fails with a name clash, and the
   replicaset stops until step 3 is done on it (see [errors applying cluster
   journal
   transactions](cluster_replication.md#errors-applying-cluster-journal-transactions)).
   On the chancellery the user X must be dropped before step 4, otherwise the
   rename fails with a regular error.
5. If X is described in the configuration, the entry of X is added to
   `global_credentials`: the config module on the chancellor adds the
   `global_config` origin to the existing cluster user X (see [origins of
   users and grants](#origins-of-users-and-grants)). The replicaset grants of X
   from step 2 are defined by an entry of X with `is_global: true` in
   `credentials` (see the rules of [the `global_credentials`
   section](#the-global_credentials-section)), and the master of each
   replicaset adds the `config` origin to them. X and its grants keep the API
   origins: `global_default` of X (step 1) and `''` of the replicaset grants
   from step 2. While they exist, removing X or a grant from the configuration
   does not drop them completely. If X must be managed only by the
   configuration, the API origins are removed after this step (dropping a user
   and revoking a grant accept the `_origin` option), for example with `tt`.
   For the `iproto.advertise.peer` user, after this step the explicit password
   can be removed from `iproto.advertise.peer` (see below).

Steps 2-4 can be automated outside of the core: for example, `tt` executes
step 2 on the masters of all replicasets, checks the result, executes step 3
(or suggests changing the configuration) and then step 4.

The cost of the conversion:

- **A gap without the user.** Between step 3 on a replicaset and applying step
  4 on it, clients of X cannot authenticate as X. For this time they can be
  switched to X', but right after step 4 is applied they have to be switched
  back to X: step 4 renames X'. If the gap has to be shortened, step 4 can be
  executed before step 3 on the other replicasets (on the chancellery step 3
  is required before step 4): then the replicasets where X still exists stop on
  the clash, and the retry right after dropping X shortens the gap to the time
  of one transaction at the cost of stopping cluster replication on them.
- **Sessions of a dropped user.** Dropping a user does not close its sessions
  now: they keep the old slot (`auth_token`), and whoever takes the freed slot
  can pass its privileges to them. It must not be relied on: after the
  conversion the clients of X have to reconnect.

In a cluster with a chancellery it is recommended to convert all users into
cluster ones, including infrastructure ones; until the conversion they keep
working as replicaset users. The conversion of the `iproto.advertise.peer`
user affects replication inside the replicaset: in the gap without the user
(see above) replicas cannot reconnect to the master as X. Like clients, they
are switched to X' for this time (by changing `iproto.advertise.peer`) and
back to X right after step 4 is applied. The password is then set in
`iproto.advertise.peer` explicitly (`login` and `password`): X' is created
through the API and is not described in the configuration, and X is in no
section between steps 3 and 5, and without an explicit password the config
module does not find it and fails to apply the configuration.

#### Alternative: extending the origins

An option was considered in which creating a cluster user X on the
chancellor, when the replicasets already have a replicaset user X, does not
lead to a name clash but extends the origins of the existing user. This is how
`box.schema.user.create()` now adds an origin to an existing user instead of
the `USER_EXISTS` error (for example, `config` to a user created through the
API). X would get the `global_default` (or `global_config`) origin and would
become a cluster one without a temporary name and without passing the objects.

The `uid` of the replicaset user X was allocated by each replicaset itself (the
maximal used one plus one), so it differs between replicasets, and some of
them may have no X at all. It is unclear how to get the same `uid` of X on all
replicasets then:

- if the `uid` of X on the chancellery is kept, cluster journal transactions
  reference it, and on the other replicasets this `uid` can belong to another
  user, and the grants and the owners end up with it;
- if X gets a new `uid` from the cluster range, extending the origins on each
  replicaset turns into a `uid` change with rewriting grants and owners, and
  it is unclear what happens to the sessions of X and its `setuid` functions;
- if the `uid` is kept different on replicasets, cluster journal transactions
  have to be patched, and this option is rejected (see [different cluster space
  identifiers on
  replicasets](cluster_replication.md#different-cluster-space-identifiers-on-replicasets)).

Besides, X would have the origins of a replicaset user (`''`, `config`) and of
a cluster user at the same time, and it would be unclear which kind it is, for
example, whether to drop it on the replicasets when the cluster user is
dropped. So the option is not accepted: creating a cluster user with the name
of an existing replicaset user fails on the chancellor and leads to a name
clash on the other replicasets (see [user identifiers](#user-identifiers) and
[origins of users and grants](#origins-of-users-and-grants)).
