# Sharded spaces

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

Sharded spaces are introduced: the data of a space is distributed over ranges --
half-intervals of the sharding key, which allow expressing both range sharding
and hash sharding. The document describes the sharding key and its mapping to
the fields of a space, the key comparison rules, the primary key and the
restrictions on indexes, the initial split, the configuration and the API of
sharded spaces, the roles of replicasets (`storage`, `router`), DDL and the
ranges bootstrap. For shards it introduces methods working with a range filter,
hints about range locations, IPROTO requests to shards, the sharding feature in
IPROTO_ID, privileges and error codes; for the Tarantool router -- the
implementation of the basic IPROTO requests. Ranges belong to colocation groups
(`box.range_group`), which define the sharding key and the initial split, see
[range_group.md](range_group.md).

## Decisions to make

- [ ] Should a node choose the cluster or the replicaset part of a sharded
      space to handle an IPROTO request depending on whether it is a router?

- [ ] Should the `router` role be assigned to a replicaset by default?

## Ranges

The data of sharded spaces is distributed over buckets. It is proposed to
support one kind of buckets for all engines -- ranges (like in aeon). Ranges
belong to a colocation group (`range_group`, see
[range_group.md](range_group.md)): each sharded space belongs to exactly one
group, and spaces of one group share ranges. The sets of ranges of different
groups are **independent**, so that the core can split a range of one space
independently of the spaces of other groups if their access patterns differ.
For example, in one space the keys are distributed so that the interval
[0;100] is hot and the range covering it is split, while in another space the
keys of this range are not hot and do not need a split.

Ranges **can express hash sharding too**: the sharding key can be a hash of a
set of columns, so the proposal does not lose expressive power compared to
vshard, but only extends it. The upgrade of existing vshard clusters without
updating tuples is described later.

Each range R is responsible for the keys of the half-interval
`[R.lower_bound, R.upper_bound)`.

The range of a tuple is determined by the rule:

```
range_id = range_of(sharding_key)
```

Where:

- sharding_key -- the sharding key defined by the group of the space: the
  fields of the space format matching the key parts of the group (see
  [API](#api)).
- range_of(...) -- an internal function that finds the range whose bounds
  contain the argument.

In general range_of(x) can change over time if the configuration allows range
splits. So range_id is not stored in a tuple explicitly. Note that even
without an explicit range_id, the predicate of a tuple belonging to a range is
a check that the key falls into the range:

```
A row belongs to range R

<=>

R.lower_bound <= sharding_key < R.upper_bound
```

So the rows of a range can be found and filtered efficiently using a TREE index
on sharding_key, and the filtering can be vectorized, for example in a MemCS
scanner with a numeric sharding_key. The core itself needs to filter and select
the rows of certain ranges in the following cases:

1. The rows of a range are selected to move it to another replicaset.
2. Some ranges stored on a shard are not active (for example, they are being
   moved or have already been moved), so read requests must filter out their
   tuples: index iterators and scanners must ignore the tuples of such ranges
   (see [filtering of inactive ranges](#filtering-of-inactive-ranges)).

*The sharding key of a tuple cannot be changed*.

Sharding is a property of the space metadata, orthogonal to the engine. So
each engine (memtx, memcs, vinyl) gets a sharded version of a space.

### Range splits and merges

Splitting a range into several ones and merging neighbouring ranges are not
fully designed yet and are not a part of the first implementation. But they are
considered a prerequisite for the API and the design proposed in this RFC: the
number of ranges, their bounds and ids are not assumed to be constant, so that
splits and merges can be added later without breaking the API.

## Sharding key derived from other fields

A popular scenario is a sharding_key that follows unambiguously from a set of
other fields. For example, a table has the field date, and the user wants to
shard by `hash(day_of_month(date))`. For this scenario the user adds a field
`hsh_day_of_month` to the tuple and uses it as the sharding key.

The value of such a field can be filled in two ways:

- Explicitly by the caller, like any other field. For example, TDB computes
  the hash itself (with the function it uses for routing requests) and passes
  the tuple with the field already filled to the core.
- By the format option `default_func=hash_day_of_month`, where
  `hash_day_of_month` is a Lua function computing the value from other fields
  of the tuple. The router applies the format defaults (`default`,
  `default_func`) to the tuple before computing the range and sends the tuple
  with the field filled to the shard. So the function must be defined on all
  instances with the `router` role; otherwise the request fails with
  `ER_NO_SUCH_FUNCTION`.

The core does not know the function that computed the value and does not check
that it matches the other fields: for the core it is a regular field that
determines the range. Whoever fills the field is responsible for its value.

It is possible to let the user declare the dependency of the sharding key
explicitly and to *forbid updating the dependency*, since the sharding_key
derived from it cannot be updated. It is not a part of the first implementation.

## Data types of the sharding key

It is proposed to support the following data types of the sharding key parts
in the initial implementation:

- Integers (`unsigned`, `integer` and fixed-width integers).
- Strings.

The exact list of field types and the comparison rules are given in [key
comparison rules](#key-comparison-rules).

Other types, including `boolean`, are not supported, and the sharding key parts
cannot be nullable (`nil` cannot be the value of a sharding key part). An
upgrade of existing TCS clusters, where the sharding key can contain such
values, is not required.

The collation of a string part of the sharding key is set in the definition of
the group (see [the group API](range_group.md#api)), and the field of the space
must have the same collation. The first implementation supports only bytewise
comparison (no `collation` or `binary`): the order of keys determines the range
of a key, so clients computing the range of a key themselves (for example,
TDB) must compare keys the same way as the core (see [key comparison
rules](#key-comparison-rules)), and supporting other collations would require
implementing them in each such client.

### Key comparison rules

Clients that compute the range of a key themselves (TDB, go-vshard-router, other
drivers) must compare sharding keys the same way as the core. This section is
the contract for such clients; the C API of the routing map (see
[routing_map.md](routing_map.md)) implements the same rules.

A client needs the comparison even if it addresses requests only by single keys,
like go-vshard-router by `bucket_id` (see "Upgrade from vshard" in
[documents](13888-builtin-sharding.md#documents)). A shard returns unavailable
keys as intervals, which can differ from the ones passed by the client: for
example, adjacent intervals can be joined, and a write of a batch can return
whole intervals between active ranges. So the client finds which of its keys
belong to the returned intervals. For `bucket_id` it is a comparison of unsigned
integers.

#### Types of key parts

The sharding key parts can have only the following field types:

- `unsigned`, `integer`;
- fixed-width integers `int8`, `int16`, `int32`, `int64`, `uint8`, `uint16`,
  `uint32`, `uint64`;
- `string` without a collation (or with `binary`).

Other types are not required in the first implementation, but can be added
later if needed.

#### Integers

Integers are compared by value, not by encoding. The same value can be
encoded in MsgPack in different ways (positive fixint, uint8..uint64,
int8..int64), so a client must decode the value and compare numbers, not
bytes.

The comparison must be correct over the whole range `[-2^63, 2^64)`: for
example, a uint64 value greater than `2^63 - 1` is greater than any negative
int64 value. In languages where unsigned and signed 64-bit integers are
different types (for example, `uint64` and `int64` in Go), they cannot be cast
to each other before the comparison.

As a consequence, range bounds cannot be compared with a key bytewise.

#### Strings

Strings are compared bytewise: first `memcmp` over the common length, and if
it is equal, the shorter string is less (that is, a prefix is less than a
string it starts). It is the same as the comparison of `string` fields without
a collation in Tarantool. UTF-8 is not validated or normalized.

#### Composite keys

Composite keys are compared lexicographically part by part in the order of the
sharding key parts (the `key` option of the group, see [the group
API](range_group.md#api)): the result is determined by the first differing
part.

#### Range bounds

- A range contains the keys of the half-interval `[lo, hi)`: the lower bound
  is included, the upper one is not.
- `null` as `lo` means `-inf`, as `hi` -- `+inf`.
- The range bounds returned by `list_ranges` (see
  [discovery](routing_map.md#discovery)) are always full sharding keys (or
  infinity).
- The ranges of a group do not intersect and cover the whole key space. A
  client can temporarily not know the location of some ranges (see [the router
  protocol](routing_map.md#router-protocol)).

#### Partial keys

A partial key (a prefix of the sharding key) is equal to any key it is a prefix
of, like partial keys in Tarantool. A client choosing the ranges for a
request by a prefix (for example, a SELECT by the first part of a composite
sharding key) chooses the ranges intersecting an interval whose bounds can be
partial keys and are each marked as included or not. For example, the
predicate `region = 'eu'` for the key `(region, customer_id)` corresponds to
the interval from `['eu']` (inclusive) to `['eu']` (inclusive), that is, all
keys starting with `'eu'`. Examples of building intervals are given in
[locating a scan](routing_map.md#locating-a-scan).

A request addressed by a key (write requests, `callrw` / `callro` of the router
with `opts.key`) must contain the full sharding key.

#### Invalid keys

If the value of a key part does not match its type (for example, a string for
an integer part, a negative value for `unsigned` or a value out of the `int8`
range) or a request addressed by a key contains fewer parts than the sharding
key, the shard returns a key type or format error (like `ER_KEY_PART_TYPE` and
`ER_EXACT_MATCH` for regular spaces), not `RANGE_IS_INACTIVE`. Otherwise the
client would retry a request that cannot succeed on any shard.

#### Out of scope

- The hash function: the core does not compute a hash. If the sharding key is a
  hash (for example, `bucket_id` after the migration from vshard), the client
  computes it itself, as now for vshard (see [sharding key derived from other
  fields](#sharding-key-derived-from-other-fields)). The rules above define
  only the comparison of the resulting key.
- The way a client learns the definition of the sharding key (field numbers
  and types) belongs to the client protocol.

## Restrictions on secondary keys

Unique secondary keys of sharded spaces are not proposed: we do not see a use
case for them at the moment.

## Primary key

The sharding key of a sharded space is not required to be a part of the
primary key. It is recommended though: if the primary key contains the
sharding key, then

- equal primary keys mean equal sharding keys, and hence equal ranges and
  equal physical locations, so the primary key is unique over the cluster and
  a primary key conflict on a range move is impossible;
- the router can execute get, update and delete by the primary key, since the
  key determines the only shard (see [SELECT](#select) and [INSERT, REPLACE,
  UPDATE, DELETE, UPSERT](#insert-replace-update-delete-upsert)).

Otherwise the primary key is unique only within a shard, and its uniqueness
over the cluster is the responsibility of the user: for example, a uuid or a
key including the replicaset id. A violation shows up depending on the
placement of the tuples:

- On one shard an INSERT, REPLACE or UPSERT whose primary key matches a tuple
  of another range fails with `ER_TUPLE_FOUND` (see [extension of shard
  methods](#extension-of-shard-methods)). The tuples of ranges inactive on the
  shard (sent away and not deleted yet, or being received) are not returned
  by reads, but take part in this check, so the conflicting tuple may be not
  visible to reads.
- On different shards the write succeeds, and the primary key gets duplicated
  over the cluster. A later move of a range with such tuples to the shard
  storing the other ones fails. The conflict may be transient (for example,
  with the tuples of a range just sent away from the receiver and not deleted
  yet); if it persists, the range gets stuck with the `DUPLICATE_KEY` reason
  (see "Rebalancer" in [documents](13888-builtin-sharding.md#documents)).

### APPEND_ONLY analytics

The use case of a primary key without the sharding key:

- The memcs engine is used.
- The user needs the most efficient insertion of columnar data. For memcs it is
  the most efficient (much faster than row by row) if the insertion is done by
  box_insert_arrow to the end of the primary key.
- The user does not need an explicit primary key, for example, they agree to
  generate it from replicaset sequences, and all lookups are done efficiently
  by skip indexes.

If the primary key contained the sharding key, the rows of a batch would be
spread over the primary key by the values of the sharding key, and the batch
insertion into a shard would turn into a set of single insertions.

The ranges of such a space are moved only if it has a secondary TREE index
whose prefix is the sharding key (see [sharding
configuration](#sharding-configuration)).

> Values of sequences of different replicasets coincide, so a generated key
> must be made unique over the cluster (for example, by including the
> replicaset id into it), or the moves of ranges conflict. Regenerating the
> primary key on a move is described in [ideas for the next
> stages](#regenerating-the-primary-key-on-a-move).

## Initial split

The number of ranges can be configured initially. It is useful if
sharding_key=hash(other_key): then reaching a certain number of ranges would
take time, during which the parallelism of working with the table would be
lower than possible. Besides, it is useful for the upgrade of vshard clusters.

The user can also know something about the sharding key: for example, a key
with not very high cardinality (for example, a year) is used. Then the user can
set the initial range bounds manually.

- If the first part of the sharding key is an integer, only the number of
  ranges can be set: the bounds are determined by splitting the value range of
  the type of the first part evenly. The other key parts are not taken into
  account: all keys with the same first part are in one range.
- If the first part of the sharding key is a string, setting only the number of
  ranges is not allowed (a DDL error): either the range bounds are set
  explicitly, or the default single range is used.

The options are given in [API](#api).

## Sharding configuration

So the configuration of a sharded space is described as follows.

When a group is created (see [the group API](range_group.md#api)):

- The sharding key is set: the names, types and collations of its parts. The
  core forbids changing the key.
- The initial number of ranges can be set if the first part of the sharding
  key is an integer, or the initial range bounds. By default a group consists
  of one range (see [initial split](#initial-split)).

When a space is created:

- The group of the space must be set. The space format must contain a field
  for each sharding key part of the group, with the same type and collation,
  not nullable. The fields are matched by name or set explicitly. The group of
  a space cannot be changed.

Ranges are created by the group bootstrap (see [ranges
bootstrap](#ranges-bootstrap)). Until the group is bootstrapped, the methods
working with the data of its spaces return an error.

Ranges of a group are moved only if each space of the group that has a
primary index has a TREE index (primary or secondary) whose prefix is the
sharding key: the core uses it to select the rows of a range on a move. A
space without a primary index is empty and is skipped. The index is not
required on the space creation, since a group may live without moves, for
example with the balancer disabled. If a space of the group has no such
index:

- the balancer does not move the ranges of the group and reports an error-level
  warning (see "Rebalancer" in
  [documents](13888-builtin-sharding.md#documents));
- `move_range` of a range of the group fails with `SHARDING_CHECK_FAILED`.

> In case of memcs the index can probably be not required: the rows of a
> range would be selected by a full scan of the sharding_key projection, which
> is more efficient than a secondary index.

### API

A sharded space is created as a cluster space with the `type = 'sharded'`
option (see [the API of cluster spaces](cluster_replication.md#api)) and the
`sharding` option, which sets the colocation group of the space (see
[range_group.md](range_group.md)):

```lua
box.schema.range_group.create('customers', {
    key = {{name = 'id', type = 'unsigned'}},
    ranges = {count = 16},
})
box.schema.space.create('customers', {
    format = {
        {'id', 'unsigned'},
        {'name', 'string'},
    },
    type = 'sharded',
    sharding = {group = 'customers'},
})
box.space.customers:create_index('pk', {parts = {'id'}})

-- Write the initial ranges to the shards, see "Ranges bootstrap".
box.range_group.customers:bootstrap()
```

The `type = 'sharded'` option is mandatory: the kind of a space is set
explicitly, as for global spaces (`type = 'global'`), and is not derived from
the presence of the `sharding` option. `type = 'sharded'` without `sharding`,
as well as `sharding` with another `type`, fails with `ER_ILLEGAL_PARAMS`. A
replicaset determines the replication group of a space by `type` in `_space`
(see [identifiers](cluster_replication.md#identifiers)).

The `sharding` options:

- `group` -- the name or id of the colocation group of the space. Mandatory.
- `key` -- the array of the format fields (names or numbers) forming the
  sharding key of the space, one per key part of the group, in the order of
  the group parts. By default -- the fields named as the key parts of the
  group. The fields must have the same types and collations as the key parts
  of the group and must not be nullable, otherwise DDL fails with
  `ER_ILLEGAL_PARAMS`.

`key` allows the spaces of a group to name the sharding key differently. For
example, the space `users` is sharded by `id`, and the space `orders` refers
to a user by the field `user_id`; both spaces are in one group, so the orders
of a user are stored with the user:

```lua
box.schema.range_group.create('users', {key = {{'id', 'unsigned'}}})
box.schema.space.create('users', {
    format = {{'id', 'unsigned'}, {'name', 'string'}},
    type = 'sharded',
    sharding = {group = 'users'},
})
box.schema.space.create('orders', {
    format = {
        {'order_id', 'uuid'},
        {'user_id', 'unsigned'},
        {'amount', 'decimal'},
    },
    type = 'sharded',
    sharding = {group = 'users', key = {'user_id'}},
})
-- The primary key does not contain the sharding key (see "Primary key").
box.space.orders:create_index('pk', {parts = {'order_id'}})
-- The index needed to move the ranges of the group.
box.space.orders:create_index('user_id', {
    parts = {'user_id'}, unique = false,
})
```

The fields of the sharding key are stored in `_space` by field numbers, so
renaming them does not change the sharding key.

The `ranges` option of a group sets the initial split:

- `{count = N}` -- N ranges obtained by splitting the value range of the type of
  the first sharding key part evenly (for example, `[0, 2^64)` for `unsigned`).
  Allowed only if the first key part is an integer and `N` is not less than 1
  and not greater than the number of values of its type (for example, 256 for
  `uint8`), otherwise ranges would be empty; in other cases DDL fails with
  `ER_ILLEGAL_PARAMS`. Range bounds are always full sharding keys, so the other
  parts of a bound are filled with the minimum value of their type: the lower
  limit for integers, an empty string for strings. The first range starts at
  `-inf` and the last one ends at `+inf`, as with explicit bounds.

  > Example: for the key `(unsigned, string)` and `count = 2` the ranges are
  > `(-inf, [2^63, ''])` and `[[2^63, ''], +inf)`.

- `{bounds = {k_1, ..., k_n}}` -- n + 1 ranges with the bounds
  `(-inf, k_1), [k_1, k_2), ..., [k_n, +inf)`. `k_i` are full sharding keys in
  strictly ascending order.
- By default -- one range `(-inf, +inf)`.

In the first implementation ranges are not split (see [range splits and
merges](#range-splits-and-merges) and "Rebalancer" in
[documents](13888-builtin-sharding.md#documents)), so the number of ranges of
the initial split should be chosen much greater than the expected number of
replicasets.

The ranges of the initial split get ids `1, 2, ..., N` in key order.

The `type` and `sharding` options cannot be changed by `alter`: the kind of a
space and its group (and hence its sharding key) are fixed when the space is
created. The exception is turning an existing replicaset space into a sharded
one on the upgrade from vshard (see "Upgrade from vshard" in
[documents](13888-builtin-sharding.md#documents)). Other DDL is restricted by
the rules of the [DDL](#ddl) section.

The sharding parameters are read-only:

```lua
tarantool> box.space.customers.sharding
---
- group: customers
  key: ['id']
...

tarantool> box.space.orders.sharding
---
- group: users
  key: ['user_id']     # set by the `key` option
...
```

The group object of a space is available as `box.space.<name>.range_group`
(`nil` for a space that is not sharded), so a group can be addressed through
any of its spaces: code working with a space can manage its group or call
functions by its ranges (for example, `bootstrap` or `callrw` on a router)
without knowing the name of the group:

```lua
local group = box.space.orders.range_group
group:bootstrap()
```

On a router `router.space.<name>.range_group` is `router.range_group.<name>` of
the group of the space.

On a router the same space is available as `router.space.<name>` (see
[router](#router)). For uniformity with the data access (for example,
`router.space.customers:get{...}`), DDL of sharded spaces is available through
the router too:

```lua
router.schema.range_group.create('customers', {
    key = {{name = 'id', type = 'unsigned'}},
    ranges = {count = 16},
})
router.schema.space.create('customers', {
    format = {...},
    type = 'sharded',
    sharding = {group = 'customers'},
})
router.space.customers:create_index('pk', {parts = {'id'}})
router.range_group.customers:bootstrap()
```

`router.schema.space.create` creates only sharded spaces (the `type = 'sharded'`
and `sharding` options are mandatory, as in `box.schema.space.create`, so that
the same options work in both APIs), and the DDL methods of
`router.space.<name>` (`create_index`, `alter`, `drop`, ...) and
`router.range_group.<name>` (`bootstrap`, `rename`, `drop`, ...) are equivalent
to the corresponding methods of `box.space.<name>` and `box.range_group.<name>`.
Like any cluster DDL, they are executed on the chancellor.

### Replicasets storing shards

The roles of replicasets in sharding are set by the existing configuration
option `sharding.roles` (a replicaset-level option currently used by vshard),
no separate options are introduced:

- `storage` -- the replicaset stores shards of sharded spaces;
- `router` -- the instances of the replicaset are routers (see
  [router](#router));
- `rebalancer` -- see the note below.

```yaml
groups:
  storages:
    sharding:
      roles: [storage]
    replicasets:
      storage-001:
        instances:
          ...
  routers:
    sharding:
      roles: [router]
    replicasets:
      router-001:
        instances:
          ...
```

Ranges are placed only on replicasets with the `storage` role:

- `:bootstrap` of a group places the initial ranges on the replicasets with the
  `storage` role and without `shutdown` whose role is confirmed by the
  chancellor (see [ranges bootstrap](#ranges-bootstrap)). The bootstrap has no
  separate parameter with a list of replicasets.
- The balancer and `move_range` move ranges only to such replicasets (see
  "Rebalancer" in [documents](13888-builtin-sharding.md#documents)).
- Routers track ranges only on such replicasets (see [the router
  protocol](routing_map.md#router-protocol)), so they do not connect to
  replicasets without shards.

The `storage` and `router` roles are independent: a replicaset can have both.

> An option where the `router` role is assigned by default can be considered:
> it is convenient and acceptable for small clusters. In large clusters, where
> there is no point in maintaining the routing map on all nodes, routers can
> be marked manually.

The metadata of sharded spaces, like of any cluster spaces, is present on all
replicasets of the cluster, but on a replicaset without the `storage` role the
shard is always empty: there are no ranges on it, so data requests on it fail
with `RANGE_IS_INACTIVE`.

> The `rebalancer` role in vshard chooses the storages where the rebalancer
> works. The balancer of the core works on the chancellor (see "Rebalancer" in
> [documents](13888-builtin-sharding.md#documents)), so an explicit `rebalancer`
> role will probably be forbidden for the sharding of the core.

> Currently the presence of `sharding.roles` in the configuration starts
> vshard. On the migration from vshard both implementations use the same roles,
> so the moment when the configuration module stops starting vshard is defined
> together with the upgrade order (see "Upgrade from vshard" in
> [documents](13888-builtin-sharding.md#documents)).

#### Immutability of the storage role

Whether a replicaset has the `storage` role cannot be changed after the
replicaset has applied the configuration. The replicaset master writes a
role flag to the WAL (for example, to `_schema`), and the replicaset refuses to
apply a configuration where the `storage` role is added or removed:

- the flag is written on the bootstrap of a new replicaset, and for a replicaset
  created before the sharding support -- on `box.schema.upgrade()`;
- until the flag is written, it is not taken from the configuration, so on the
  migration from vshard the role must be set in the configuration before
  `box.schema.upgrade()` (vshard storages have it anyway);
- on the start of an instance with a configuration where the role differs from
  the written one, applying the configuration fails; on a configuration reload
  the change is rejected, the instance keeps working with the previous
  configuration, and the error is shown in the alerts (`config:info()`). The
  written flag is replicated, so all instances of the replicaset, including
  replicas, perform the check.

The `router` role is not immutable: it can be added and removed.

The configuration is applied by each instance independently, so nodes of other
replicasets (the chancellor, routers) can apply a configuration with a changed
role of a foreign replicaset. So the chancellor and routers compare the
configuration with the flag written by the replicaset (for example, when
connecting to its master), and on a mismatch do not use the replicaset: a
router does not accept ranges from it, and the balancer does not plan moves
from and to it and reports the mismatch by the `storage_role_mismatch` warning
in the balancer status (see "Rebalancer" in
[documents](13888-builtin-sharding.md#documents)).

Since the `storage` role is immutable, a replicaset with shards cannot be
turned into a replicaset without shards and vice versa. A new replicaset with
shards is added to the configuration with the `storage` role right away: it
contains no data and so receives ranges. A replicaset with shards is excluded
from the cluster via `shutdown` (see "Rebalancer" in
[documents](13888-builtin-sharding.md#documents)) and then removed from the
configuration.

On the migration from vshard the `storage` role is already set on vshard
storages. The bootstrap with `from_vshard = true` checks that all replicasets
where vshard stores buckets have the `storage` role.

## Router

The routing map is the aggregated information about all ranges of a colocation
group:

- The range bounds.
- The replicasets storing them.

To execute cluster requests, some nodes of the cluster must maintain the
routing map. To maintain it, a node goes to all [discovery
sources](routing_map.md#discovery), requests the information about ranges and
follows its updates, initiated by the balancer or by the user. There is no
practical point in following this information on every node of the cluster: most
of the time they would not use it, while its updates could create extra network
load, since each node would connect to all the sources.

It is proposed to call routers the nodes that maintain the information about
ranges and allow executing requests over sharded spaces based on it. Whether a
node is a router is set by the existing option `sharding.roles` (see
[replicasets storing shards](#replicasets-storing-shards)):

```yaml
router-001:
    sharding:
        roles: [router]
```

On a router sharded spaces are available through `router.space`.

The identifiers of sharded spaces and their indexes are the same over the
whole cluster, so there is no separate C API to look up router spaces by name:
`box_space_id_by_name` and `box_index_id_by_name` are used. The part of the
space (the router or the shard) is chosen by the API executing the request, not
by the identifier.

## DDL

Only DDL whose result does not depend on the data of shards is allowed for
sharded spaces. The data of shards is not in the cluster journal, so DDL
checking existing tuples could succeed on one replicaset and fail on another,
and supporting it would complicate the initial implementation.

Allowed:

- creating, renaming, `truncate` and dropping a space;
- creating, renaming and dropping a colocation group (see [lifetime of a
  group](range_group.md#lifetime-of-a-group));
- turning a replicaset space into a sharded one on the upgrade from vshard
  (see "Upgrade from vshard" in
  [documents](13888-builtin-sharding.md#documents));
- creating the primary index while there is none: without a primary index no
  data can be written to the shard, so the shard is guaranteed to be empty;
- creating a non-unique secondary index whose parts refer to format fields
  with the same type and the same nullability (without JSON paths and
  multikey);
- renaming and dropping an index, including the TREE index needed for moves (see
  [sharding configuration](#sharding-configuration)): DDL of a bootstrapped
  group is executed without moves (see below), and the index is checked before
  the next move;
- adding nullable fields to the end of the format and renaming fields,
  including the fields of the sharding key.

Other DDL checking existing tuples (a unique secondary index, changing index
parts, narrowing a field type, `is_nullable = false`, ...) fails for sharded
spaces.

In the first implementation DDL of spaces of a bootstrapped group is executed
only with the balancer disabled and without unfinished range moves (see
"Rebalancer" in [documents](13888-builtin-sharding.md#documents)).

Space options:

- `is_sync` is set the same way as for replicaset spaces: a write to a shard is
  a replicaset transaction.
- `is_local`, `temporary` and `type = 'data-temporary'` are forbidden: the
  data of a shard is replicated inside the replicaset (see
  [identifiers](cluster_replication.md#identifiers)) and must survive a restart
  and a master change.

Triggers of a sharded space are defined only by cluster functions and are the
same on all shards, local triggers are forbidden (see [triggers of sharded
spaces](cluster_triggers.md#triggers-of-sharded-spaces)).

## Shards and the router

The sections below describe the ranges bootstrap, the work of shards and the
router with sharded spaces and the client protocol. The routing map is
described in [routing_map.md](routing_map.md), range references -- in
[range_ref.md](range_ref.md), balancing -- in "Rebalancer" in
[documents](13888-builtin-sharding.md#documents).

### Ranges bootstrap

The ranges of a colocation group are created by the group bootstrap, which is
executed separately from the group creation: it checks the replicasets and
fixes the placement of the initial ranges. The index needed for moves is
checked separately, before each move (see [sharding
configuration](#sharding-configuration)).

The bootstrap is done once per group and is a DDL transaction of the cluster
journal: when its transaction is applied, the ranges of the group are written
to the ranges storage.

```lua
-- Bootstrap the ranges of the range group.
--
-- The initial ranges are placed round-robin in key order on the
-- replicasets with the `storage` role in `sharding.roles`, without
-- `sharding.shutdown` and with the role confirmed by the chancellor
-- (see step 2 below).
--
-- opts.from_vshard -- take the ranges and their locations from the vshard
--                     layout, see "Upgrade from vshard".
-- opts.timeout     -- max time to wait for the checks on the shards and
--                     the commit of the bootstrap transaction.
box.range_group.<name>:bootstrap(opts)
```

The method is executed only on the chancellor (on other nodes it fails with
`NOT_CHANCELLOR`), since the bootstrap is a DDL transaction of the cluster
journal. A repeated call fails with `SHARDING_ALREADY_BOOTSTRAPPED`. The
methods working with the data of a space are available when the group is
bootstrapped.

The group bootstrap:

1. With `from_vshard = true` checks the state of vshard on the replicasets (see
   below).
2. Without `from_vshard` computes the placement of the initial ranges: the
   ranges in key order are distributed round-robin over the replicasets with
   the `storage` role and without `shutdown` for which the chancellor has
   confirmed the `storage` role written by the replicaset (see [immutability of
   the storage role](#immutability-of-the-storage-role)). Replicasets that are
   not started yet (they have no uuid) or whose role could not be checked, as
   well as replicasets with a role mismatch, are skipped. If there are no
   suitable replicasets, the bootstrap fails with `SHARDING_CHECK_FAILED`.
3. Writes the bootstrap transaction to the cluster journal. It marks the group
   as bootstrapped and contains the id, the bounds and the replicaset (uuid) of
   each initial range (with `from_vshard = true` -- a flag that the placement
   is taken from `_bucket` of each replicaset).

If ranges are stored on replicasets (see "Ranges storage" in
[documents](13888-builtin-sharding.md#documents)), each replicaset with the
`storage` role, applying the bootstrap transaction from the cluster journal,
writes the metadata of its ranges (the bounds, the initial epoch, the `active`
status) to `_ranges` itself: the chancellor does not need to connect to the
replicaset masters to write the ranges. If ranges are stored on the chancellery,
the bootstrap transaction itself writes them to the space of the group. After
the transaction is applied, the ranges become visible to routers through
[discovery](routing_map.md#discovery).

Such a bootstrap:

- Is atomic without 2PC: the bootstrap transaction is either in the cluster
  journal, and then all replicasets apply it, or it is not, and no replicaset
  gets ranges. There is no partial bootstrap, so it does not need retries.
- Fixes the placement in the transaction instead of computing it on applying.
  So a configuration change after the bootstrap (for example, adding a
  replicaset or `shutdown`) cannot make a range active on two shards. A
  replicaset added after the bootstrap receives ranges from the balancer.
- Makes the bootstrapped flag metadata of the group in the cluster journal,
  not a state of the shards. Like any DDL transaction of the cluster journal,
  the bootstrap transaction increases the [schema
  revision](#schema-synchronization) of all spaces of the group. So a request
  with a revision (including any request of the Tarantool router) to a
  replicaset that has not applied the bootstrap transaction yet waits for it by
  the general rule of revisions instead of failing. A request without a
  revision (for example, `box.sharding.call`) to such a replicaset fails with
  `SHARDING_NOT_BOOTSTRAPPED`; the client retries it within the request
  timeout, as with `RANGE_IS_INACTIVE` on a replica. A replicaset that has
  applied the transaction but does not store the range of the request responds
  with `RANGE_IS_INACTIVE`.

Before the group bootstrap the methods working with the data of its spaces fail
with `SHARDING_NOT_BOOTSTRAPPED` (see [error codes](#error-codes)).

The bootstrap with `from_vshard = true` is described in "Upgrade from vshard"
in [documents](13888-builtin-sharding.md#documents).

The difference from aeon: in aeon a space initially always has a single range,
and ranges belong to a space, not to a separate object. We want to be able to
set the initial split, in particular for old vshard layouts (see "Upgrade from
vshard" in [documents](13888-builtin-sharding.md#documents)).

### Extension of shard methods

TDB will have an embedded distributed SQL engine with the following pattern of
handling an SQL query:

1. Build the query plan. Find the scans of spaces in it.
2. Determine the filters of each scan.
3. Get the list of replicasets of a scan and the keys to be read from each of
   them.
4. Go to the corresponding storages and execute a part of the query over the
   corresponding keys.

   > Note: some ranges of these keys may no longer be on the storage, so the
   > router has to retry the part of the query over them on the storages they
   > moved to (consistent map-reduce).

For step (4) the read methods of a shard get an additional argument -- a [range
filter](#range-filters).

#### Range filters

A range filter is a list of intervals of the sharding key to be read:

```C
/** A list of intervals of the sharding key. */
struct range_filter {
    /**
     * Intervals in any order, they can intersect. See struct key_interval
     * in "Locating a scan" of routing_map.md.
     */
    const struct key_interval *intervals;
    size_t interval_count;
};
```

The router builds the filter of each replicaset by the routing map (see
[locating a scan](routing_map.md#locating-a-scan)) and sends it to the shard.
The shard checks that all the keys of the filter belong to its active ranges
(see [checking a filter](#checking-a-filter)).

The filter contains keys rather than range ids, so:

- A scan can read a part of a range.
- A split or a merge of ranges does not make a filter outdated: the shard
  checks only that it stores the keys. A merge of a range to be retried with an
  already processed one is not a special case either (see [merge of a processed
  range](routing_map.md#merge-of-a-processed-range)).
- The intervals of neighbouring ranges located on one replicaset are joined into
  one.

> Question: why is the filter a separate argument rather than a part of the key
> of the read?
>
> Answer: suppose primary_key=(a, sharding_key) and the primary index is a TREE.
> Then a predicate on sharding_key cannot be expressed as a key of this index.
> Besides, with a filter the shard reports the keys it does not have, while a
> key of a read just returns nothing.

**A filter can be large.** If neighbouring ranges are located on different
replicasets (which is typical for hash sharding), their intervals cannot be
joined, and a scan over all ranges sends an interval per range. An interval with
`unsigned` bounds takes up to 23 bytes in
[MsgPack](#serialization-of-range-filters), so a full scan of a shard with 10000
ranges needs a filter of about 230 KB in each request. A range with a single key
takes less: up to 11 bytes, and 5 bytes for a typical `bucket_id`.

##### Alternative: sets of range ids

The considered alternative: the box and IPROTO methods take only a set of range
ids. It is more compact (for example, it can be a bitset), and the shard checks
it without comparing keys. But a set of ids cannot express a part of a range,
which is needed for the bounds of a scan and for retries after [a
merge](routing_map.md#merge-of-a-processed-range). There are two ways to deal
with it:

- The client filters the received rows itself. Then the shard reads and sends
  extra rows, `limit`, `offset` and the results of `len` and `count` include
  them, and each client has to compare keys.
- The methods take both a set of ids and filters for the ranges to be read
  partially. Such an API is more complex: two arguments must be consistent with
  each other, both are needed in all methods, in IPROTO and in references, and
  the ids become outdated after splits and merges.

So the single filter is chosen for its simplicity at the cost of the size.

#### Active ranges

Ranges belong to a colocation group, so the C API working with ranges takes
the id of the group, not of a space (as `box_range_ref`, see [C
API](range_ref.md#c-api)): the active ranges and the references are the same
for all spaces of the group. A caller starting from a space (for example, a
scan in a query plan) gets the group by a helper:

```C
/** The id of the range group of a sharded space. */
int
box_range_group_id_by_space(uint32_t space_id, uint32_t *group_id);
```

A function is added to find out which part of a filter is active on the shard:

```C
/**
 * Split the filter into the part covered by the active ranges of the group
 * and the rest. The results are allocated on the region of the current
 * fiber. `active` and `inactive` can be NULL if not needed.
 */
int
box_range_filter_check(uint32_t group_id, const struct range_filter *filter,
                       struct range_filter *active,
                       struct range_filter *inactive);
```

For a group that is not bootstrapped yet, `box_range_filter_check` (as well as
`box_range_ref`) fails and sets the `SHARDING_NOT_BOOTSTRAPPED` error in
diag.

Then TDB can execute the query only over the active part:

```C
// somewhere in TDB, `filter` is the filter sent by the router:
uint32_t group_id;
struct range_filter active, inactive;
if (box_range_group_id_by_space(space_id, &group_id) != 0 ||
    box_range_filter_check(group_id, filter, &active, &inactive) != 0)
    return -1;
// Execute this query passing `active` to the read methods.
// `inactive` is returned to the router / connector, where the query
// should be retried over it.
```

Together with the inactive part the shard returns the locations of its ranges if
it knows them (for example, a range was sent from this shard). The router uses
them as hints for the routing map, see [hints](routing_map.md#hints) and [hints
in a shard response](#hints-in-a-shard-response). The shard also reports which
keys are [not ready](#keys-that-are-not-ready-in-a-shard-response).

#### Checking a filter

The shard keeps its active ranges in a tree ordered by `lo`. To check a filter
it sorts the intervals by `lo` and traverses them together with the tree:

1. For the next interval, if the current range of the iterator does not contain
   its lower bound, the iterator is moved to the range containing it: to the
   next range if it fits, otherwise by a lookup in the tree.
2. The iterator goes forward while the interval is not finished and the next
   active range adjoins the previous one. The keys that are not covered
   by active ranges form the inactive part of the filter.

So the check costs O(F * log F) for sorting F intervals (O(F) if they are
sorted, as the ones got from the routing map), O(log R) for each repositioning
and O(1) for each visited range. The intersecting intervals are joined on the
way: each tuple is read once.

#### Read methods

The argument `const struct range_filter *filter` is added to the following
methods working with an implicitly defined set of rows:

- box_index_iterator
- box_index_len
- box_index_get
- box_index_min
- box_index_max
- box_index_count
- box_index_iterator_with_offset
- box_index_arrow_stream

**It breaks the public C API**: most of these functions are available to
modules, so the modules calling them must be updated and rebuilt, even if they
do not use sharded spaces (`NULL` is passed then).

> Alternative: keep the existing functions, which read all active ranges of a
> sharded space, and add new ones with the filter (for example,
> `box_index_iterator_filtered`). Existing modules keep working without changes.
> The price is a duplicate of each read method, including the ones of read
> views, and a module that is not aware of sharding can silently get an
> incomplete result: it gets no error if a range has moved away.

The semantics of the argument:

- For non-sharded spaces NULL is always expected. Otherwise:
- NULL means reading all ranges of the group of the space active on the shard.
- If the active ranges do not cover the filter completely, the method returns
  the `RANGE_IS_INACTIVE` error with the inactive part of the filter.
- Otherwise only the tuples whose sharding key belongs to one of the intervals
  are read.
- An empty filter (without intervals) reads nothing, unlike NULL. For example,
  `box_range_filter_check` returns an empty active part if the shard has none of
  the needed ranges.
- A malformed filter is an `INVALID_RANGE_FILTER` error. A key part of a wrong
  type is an `ER_KEY_PART_TYPE` error (see [invalid keys](#invalid-keys)). An
  interval with `lo` greater than `hi` is empty.
- The filter is copied, so it can be freed when the method returns, even if it
  has created an iterator or a stream.

The ranges of the references bound to the current fiber are considered active
too (see [reading under RO
references](range_ref.md#reading-under-ro-references)).

The filter is checked and the inactive ranges are determined when a method is
called or an iterator (a stream) is created. So **a read that yields must hold
references on its ranges and pass a filter covered by them** (RO references are
enough, see [C API](range_ref.md#c-api)). Otherwise the result can be silently
wrong:

- Without references a range can be sent and its rows deleted by GC between two
  steps of an iterator: the result is incomplete.
- Without a filter the iterator can return a part of the rows of a range that
  the shard started to receive after the iterator was created. References do not
  help here: they cannot be taken on such a range.

For example, `pairs` over a shard with yields or a SELECT in vinyl without a
filter do not guarantee a consistent set of ranges.

The same argument is added to the similar methods of read views. For a read
view the check is done against the active ranges in the read view.

> Consequence: without a filter a read by a key from a range that is inactive on
> the shard (already moved away or not received yet) returns an empty result,
> since the tuples of inactive ranges are filtered out. If the caller needs to
> distinguish a missing tuple from an inactive range (for example, the router),
> it passes a filter explicitly (for a read by a key -- the single sharding key)
> and gets the `RANGE_IS_INACTIVE` error with a hint in such a case.

The read methods of a sharded space in Lua (`box.space.<name>`,
`box.space.<name>.index.<index>`) on a shard accept a filter in the optional
`range_filter` option by the same rules as `filter` in the C API: by default it
is `nil`, and the read is executed over all ranges active on the shard. The
option is an array of intervals as in the [MsgPack
format](#serialization-of-range-filters). An analogue of
`box_range_filter_check` is provided for Lua. A read by a key from an inactive
range without an explicit `range_filter` returns an empty result, not an error:

```lua
-- Key 1 belongs to a range that has been sent away from this shard
-- (or has not been received yet): its tuples are filtered out.
tarantool> box.space.customers:get{1}
---
- null
...

-- With an explicit filter the same read fails with RANGE_IS_INACTIVE.
tarantool> box.space.customers:get({1}, {range_filter = {{{1}}}})
---
- error: ...
...
```

It does not concern `router.space.<name>`: the router computes the set of
ranges by the routing map itself.

Besides, some write methods of sharded spaces must start checking that the
tuples they write belong to the set of active ranges.

These are methods such as:

- box_insert
- box_replace
- box_delete
- box_update
- box_upsert
- box_insert_arrow

The range of an operation is determined by its sharding key:

- INSERT, REPLACE and `box_insert_arrow` -- by the new tuples;
- UPSERT -- by its tuple argument;
- UPDATE and DELETE -- by the key, if the primary key contains the sharding
  key, otherwise by the tuple found by the key.

The operations of UPDATE and UPSERT cannot change the fields of the sharding
key (`ER_UNSUPPORTED`): it would move the tuple to another range, possibly
located on another shard.

If the primary key contains the sharding key, equal primary keys mean equal
sharding keys, so the operations need no lookup of the existing tuple.
Otherwise:

- A REPLACE or UPSERT whose tuple has another sharding key than the existing
  tuple with the same primary key fails with `ER_TUPLE_FOUND` (see [primary
  key](#primary-key)). **It is a user visible change for UPSERT**: usually an
  UPSERT does not fail because of an existing tuple.
- REPLACE, UPSERT and DELETE read the existing tuple. In vinyl they are
  executed without a read now, so they become slower for such spaces.

So the old and the new tuple of an operation always belong to one range.

The write methods have no filter argument: the range is determined by the tuples
of the operation unambiguously.

If the range of an operation (for batch methods, of at least one row) is
inactive on the shard or [locked for
writes](range_ref.md#writes-to-a-range-being-moved), the whole operation fails
and writes nothing. For batch methods (`box_insert_arrow`) it means that the
whole batch is rejected, even if the range of only a part of its rows is
inactive: the shard checks all rows of the batch before writing. A partial batch
application is not supported in the first implementation: the router splits
batches by the routing map, so an inactive range in a batch means that the range
is being moved or the routing map of the router is outdated, which is rare.

The error has the `RANGE_IS_INACTIVE` code (see [error codes](#error-codes))
and contains in the payload:

- `ranges` -- the inactive keys of the operation in the [range
  filter](#serialization-of-range-filters) format. All of them are returned, not
  only the first one found, so that the router can update all the locations of a
  batch in one retry. For a large batch the shard can return the whole intervals
  between its active ranges instead of single keys.
- `hints` -- the locations of the inactive ranges known to the shard in the
  [hints](#hints-in-a-shard-response) format.
- `not_ready` -- the part of `ranges` that is [not
  ready](#keys-that-are-not-ready-in-a-shard-response), in the same format as
  `ranges`. It includes the keys of ranges locked for writes whose move can
  still be cancelled: they are active for reads, but not writable.

The router passes the hints to the routing map, waits for the locations to be
updated or, for the keys that are not ready, for a short delay (see [waiting
for an update](routing_map.md#waiting-for-an-update)), splits the rows of the
batch again by the updated routing map and retries the write on the
corresponding shards. The error rejects only the operation: if it was executed
inside a transaction, the transaction continues by the usual rules of a
statement error.

> Looking up the range of a key takes at least O(log R), where R is the number
> of ranges. It probably will not affect batch operations much, since the
> table of ranges will most likely fit into the L1 cache. However, if we notice
> significant performance drops in the future, we do not exclude an unsafe API,
> where the caller guarantees that it does not insert or update a key of an
> inactive range, but it seems unlikely.

#### Filtering of inactive ranges

The tuples of inactive ranges stay on a shard while a range is being received
and after it is sent, until GC deletes them. The shard keeps an explicit list
of such ranges: the inactive ranges that may have tuples on the shard. Usually
the list is short: it contains only the ranges being moved to or from the shard
and the sent ranges not deleted yet.

Reads filter tuples by this list. The ranges of the references bound to the
fiber (see [reading under RO
references](range_ref.md#reading-under-ro-references)) are excluded from the
list for the read: their tuples are returned and counted.

- Fast path: if the list is empty, a read without a filter is executed
  as for a regular space, without checking the tuples.
- Otherwise the sharding key of each tuple is compared with the bounds of the
  ranges of the list. The range of the tuple is not looked up among all ranges
  of the group, so the cost of the check depends only on the length of the
  list.
- With an explicit filter the tuples of active ranges that do not match it are
  filtered out too: the sharding key of a tuple is compared with the intervals
  of the filter or with the excluded intervals, whichever list is shorter. If
  the sharding key is a prefix of the index, the excluded intervals can be
  skipped without reading their tuples.
- In memcs with an integer sharding key (for example, a hash) the keys of a
  batch of rows are filtered by the bounds of the list in a vectorized way
  before the rows are processed.

**Reads of a shard become slower while it stores tuples of inactive ranges**
(during moves and until GC) **or an explicit filter is passed**, and stay as
fast as for a regular space otherwise.

`box_index_len` without a filter stays O(1) in memtx: each index keeps the
number of its entries of the tuples of each range of the list, and `len` returns
the total number of entries minus their sum. Writes to inactive ranges are
forbidden, so the numbers change only by the move, GC, index creation and
`truncate`:

- the rows of a range being received are counted as they are inserted;
- the rows of a sent range are counted when the range becomes inactive: its
  tuples are read through the index needed for moves, and for each index the
  number of its entries of these tuples is computed (it differs from the
  number of tuples for an index with `exclude_null` or a multikey one), which
  costs as much as reading the range for the move;
- GC decreases the number as it deletes the rows;
- creating an index computes its numbers for the ranges of the list while it
  is built, since the build reads all tuples anyway;
- `truncate` resets the numbers to zero together with the tuples;
- a range leaving the list (activated on the receiver or deleted by GC) takes
  its number with it.

`box_index_count` and `box_index_iterator_with_offset` are O(log n) in a
memtx TREE now: they use the offsets of the tree. On the fast path they stay
so. Otherwise:

- for an index whose prefix is the sharding key, the tuples of each excluded
  interval are counted by the offsets of its bounds and subtracted (or the
  tuples of each interval of the filter are added up), which costs O(log n) per
  interval;
- for other indexes the tuples are counted or skipped by iterating with
  filtering, which costs O(n).

**`box_index_count`, `box_index_iterator_with_offset` and `box_index_len` with
an explicit filter become O(n) for indexes whose prefix is not the sharding
key** while the shard stores tuples of inactive ranges or an explicit filter is
passed. `box_index_len` with an explicit filter is counted the same way as
`box_index_count`.

A read view captures the list of inactive ranges and the numbers of their
tuples at its creation, so a move or GC finished later does not change what
the read view returns.

#### Serialization of range filters

The router passes a [range filter](#range-filters) to a shard in a request, and
the shard returns the part of it over which the request was not executed. TDB
uses its own protocol for that, so the core provides only the MsgPack encoding
of a filter, and TDB embeds it in its message as bytes.

The format is public: the router and the shard can have different versions
during a cluster upgrade, and external clients (for example, go-vshard-router)
must be able to encode it without the C API. It is a MsgPack array of intervals
of the sharding key in any order. An interval is one of:

- `[lo, is_lo_inclusive, hi, is_hi_inclusive]`, where `lo` and `hi` are MsgPack
  arrays, possibly partial keys, `nil` means infinity;
- `[lo]` -- the single key `lo`, the same as `[lo, true, lo, true]`. A partial
  key means all keys starting with it.

The keys are compared by the [key comparison rules](#key-comparison-rules). An
empty array is an empty filter, which reads nothing.

> Example: `[[[7]], [[20], true, [50], false]]` means the key `7` and the keys
> `[20, 50)`.

> The short form matters for spaces migrated from vshard: each bucket is a
> range with a single key, so a set of buckets is encoded without repeating the
> keys.

```C
/** Size of the MsgPack encoding of the filter. */
size_t
range_filter_mp_sizeof(const struct range_filter *filter);

/**
 * Encode the filter to MsgPack. The buffer must be at least
 * range_filter_mp_sizeof() bytes. Returns the end of the encoded data.
 * An interval with two equal inclusive bounds is encoded as `[lo]`.
 */
char *
range_filter_mp_encode(const struct range_filter *filter, char *data);

/**
 * Decode a filter from MsgPack, advance `*data` past it. The keys point
 * into the decoded data, so it must outlive the filter. The filter is
 * allocated with a single malloc() and must be freed by the caller.
 * Returns NULL and sets diag on invalid input.
 *
 * Only the format is checked. The types of the keys are checked by the
 * method the filter is passed to.
 */
struct range_filter *
range_filter_mp_decode(const char **data, const char *data_end);
```

The functions do not access the state of the shard, so they can be called from
any thread (for example, from tokio on the router). As all functions of this RFC
callable from any thread, they require the thread to be a cord (see [the
overview of the routing map](routing_map.md#overview)).

#### Hints in a shard response

Together with the part of the filter over which the request was not executed,
the shard returns the locations of its ranges known to it (see
[hints](routing_map.md#hints)):

```C
/**
 * For each range that intersects the filter and is not active on this
 * shard, find its location known to the shard: the replicaset it was sent
 * to and the epoch it was sent with. Ranges with unknown locations are
 * skipped. Hints are built only from committed range records (see
 * "Discovery") and only for moves that can no longer be cancelled.
 *
 * The result is encoded to MsgPack into `buf` (see the format below).
 */
int
box_range_hints_encode(uint32_t group_id,
                       const struct range_filter *inactive,
                       struct ibuf *buf);

/**
 * Decode hints received from a shard. Hint strings point into the
 * decoded data, so it must outlive the hints. The hints array is
 * allocated with malloc() and must be freed by the caller. Returns -1
 * and sets diag on invalid input. Can be called from any thread.
 */
int
routing_map_hints_mp_decode(const char **data, const char *data_end,
                            struct routing_map_hint **hints,
                            size_t *hint_count);
```

The hints format is public too: for example, a MsgPack array of records
`[range_id, epoch, replicaset_uuid]`, where `replicaset_uuid` is a string with
the replicaset uuid, as in `location` of a range record in
[discovery](routing_map.md#discovery). Decoded hints are passed to
`routing_map_hint()` as is (it can be called only from tx).

#### Keys that are not ready in a shard response

The shard also returns which of the keys are [not
ready](routing_map.md#ranges-that-are-not-ready): the client must retry the
request over them after a delay instead of waiting for a new location.

```C
/**
 * Find the part of `inactive` about which the shard has no committed
 * record that its range was moved away or removed. `inactive` is the part
 * of a filter that was unavailable for the request. Such keys have no
 * hints. The result is allocated on the region of the current fiber.
 */
int
box_range_filter_not_ready(uint32_t group_id,
                           const struct range_filter *inactive,
                           struct range_filter *result);
```

It is a separate filter rather than an error code, since one request can meet
both the ranges that have moved away and the ones that are not ready. It must be
built together with the hints without yields, so that they describe the same
state.

### Requests to shards

Requests to a shard (the replicaset part of a sharded space) are made not only
by TDB and the Tarantool router, but also by client routers that maintain the
routing map themselves (for example, go-vshard-router) and access shards
directly by regular IPROTO requests. For them a shard must give the same
guarantees as the C API: a request is either executed over the needed ranges,
or explicitly reports the ranges over which it was not executed and returns
hints.

#### Requests over a range filter

A client passes the keys over which the request must be executed. For that a
field is added to the body of IPROTO_SELECT:

- `IPROTO_RANGE_FILTER` -- a filter in the [range
  filter](#serialization-of-range-filters) format.

The field is optional, like the `filter` argument in the C API (see [extension
of shard methods](#extension-of-shard-methods)): without it the request is
executed over all ranges active on the shard, and a read by a key from an
inactive range returns an empty result. A client that needs to distinguish a
missing tuple from an inactive range passes the filter explicitly (for a read by
a key -- the sharding key). Write requests do not need the field: the shard
determines the range by the key and checks that it is active itself.

A request with `IPROTO_RANGE_FILTER`, like a request with the `IPROTO_SHARD`
flag (see [implementation of the basic IPROTO
requests](#implementation-of-the-basic-iproto-requests)), is always addressed to
the replicaset part of the space (like `box.space`), even if the instance is a
router. Other requests to a shard must contain `IPROTO_SHARD`: without it an
instance with the `router` role routes the request, and an instance without it
rejects the request with `NOT_ROUTER`.

The semantics differs from the `filter` argument of `box_index_*`: the active
ranges do not have to cover the filter. The shard executes the request over the
active part of the filter (holding RO references on its ranges during the
execution, see [lock API for ranges](range_ref.md#lock-api-for-ranges)) and
returns the rest in the response together with the data:

- `IPROTO_UNAVAILABLE_RANGES` -- the part of `IPROTO_RANGE_FILTER` over which
  the request was not executed, in the same format. The field is absent if the
  request was executed over the whole filter.
- `IPROTO_RANGE_HINTS` -- the locations of the unavailable ranges known to the
  shard in the [hints](#hints-in-a-shard-response) format.
- `IPROTO_NOT_READY_RANGES` -- the part of `IPROTO_UNAVAILABLE_RANGES` that is
  [not ready](#keys-that-are-not-ready-in-a-shard-response), in the same format.
  The field is absent if there are no such keys.

The filter is applied together with the key and the iterator of the request and
before `limit` and `offset`.

The client passes the hints to its routing map, updates the locations and
retries the request over `IPROTO_UNAVAILABLE_RANGES` on other shards, merging
the results. The keys that are not ready are retried after a delay (see [waiting
for an update](routing_map.md#waiting-for-an-update)). `limit`, `offset` and
`IPROTO_AFTER` apply to one request to a shard: merging the results and
pagination over several shards are the client's task.

Errors in the filter are reported the same way as for the [read
methods](#read-methods).

### Sharding feature in IPROTO_ID

Clients that access shards directly (go-vshard-router and other drivers) must
be able to learn whether the server supports the sharding protocol before
relying on its semantics. For that a feature is added to the `IPROTO_FEATURES`
list, which a client and a server exchange in IPROTO_ID (a working name):

- `IPROTO_FEATURE_SHARDING` -- support of the sharding protocol. It is
  introduced together with a protocol version bump.

The feature is mandatory, because an old server does not reject requests with
new keys: unknown keys are skipped when the body of DML and SELECT requests is
decoded (`xrow_decode_dml`). So without checking the feature:

- a SELECT with `IPROTO_RANGE_FILTER` on an old server is executed over the
  whole space: the client gets duplicates and the tuples of ranges that have
  already moved;
- an old server does not return `RANGE_IS_INACTIVE`, `IPROTO_UNAVAILABLE_RANGES`
  and hints, so the client cannot learn that the result is incomplete or wrong.

It is possible, for example, during a rolling upgrade, when some instances
still run the old version, or on a client configuration error.

The feature covers:

- the `IPROTO_SHARD` flag (see [implementation of the basic IPROTO
  requests](#implementation-of-the-basic-iproto-requests));
- the `IPROTO_RANGE_FILTER` field in requests and the
  `IPROTO_UNAVAILABLE_RANGES`, `IPROTO_RANGE_HINTS` and
  `IPROTO_NOT_READY_RANGES` fields in responses (see [requests over a range
  filter](#requests-over-a-range-filter));
- the `RANGE_IS_INACTIVE` error and the format of its payload (inactive
  keys, hints and keys that are not ready);
- the `IPROTO_TIMEOUT` field in SELECT and DML requests (see [request
  timeout](#request-timeout));
- the `IPROTO_SPACE_REVISION` field and the `SCHEMA_REVISION_MISMATCH` error
  (see [schema synchronization](#schema-synchronization));
- the `box.sharding.ranges` watcher key and the `list_ranges` call (see
  [discovery](routing_map.md#discovery));
- calling a function under a range reference and session references (see
  [calling a function under a range
  reference](range_ref.md#calling-a-function-under-a-range-reference) and
  [references bound to a session](range_ref.md#references-bound-to-a-session)).

Requirements to a client: the client executes IPROTO_ID on connecting to a
shard instance and, if the server does not report `IPROTO_FEATURE_SHARDING`,
does not use this connection for requests to sharded spaces and reports an
error instead of sending requests without guarantees.

The server does not use the feature reported by the client: only clients
supporting the new keys send them. Old clients accessing sharded spaces by
regular requests see the changes too: a write to an inactive range fails with
`RANGE_IS_INACTIVE`, a request to a group that is not bootstrapped -- with
`SHARDING_NOT_BOOTSTRAPPED`, and reads without `IPROTO_RANGE_FILTER` do not
return the tuples of inactive ranges.

Further extensions of the sharding protocol (for example, range splits or
cluster transactions) introduce their own features instead of changing the
semantics of `IPROTO_FEATURE_SHARDING`.

### Public API of shards

All functions of a shard needed by client routers are public and live in the
`box.sharding` namespace, so that a client can call them via IPROTO_CALL, and
their signatures and result formats are a part of a documented and stable
protocol:

| Function / key                    | Purpose |
|-----------------------------------|---------|
| `box.sharding.ranges` (watcher)   | Notification about range changes, see [discovery](routing_map.md#discovery). |
| `box.sharding.list_ranges`        | Paged listing of range changes, see [discovery](routing_map.md#discovery). |
| `box.sharding.call`               | Calling a function under range references, including session ones, see [calling a function under a range reference](range_ref.md#calling-a-function-under-a-range-reference). |
| `box.sharding.range_filter`       | The keys to process, for a function called by `box.sharding.call`, see [calling a function under a range reference](range_ref.md#calling-a-function-under-a-range-reference). |
| `box.sharding.range_ref`          | Take range references bound to the session, see [references bound to a session](range_ref.md#references-bound-to-a-session). |
| `box.sharding.range_ref_extend`   | Take references on more ranges and add them to existing session references. |
| `box.sharding.range_unref`        | Drop session references. |
| `box.sharding.refs_info`          | All references of the instance, see [monitoring of references](range_ref.md#monitoring-of-references). |

Requirements to these functions:

- They are available with `IPROTO_FEATURE_SHARDING` (see [sharding feature in
  IPROTO_ID](#sharding-feature-in-iproto_id)). Incompatible changes of
  signatures and result formats are introduced only together with a new
  feature.
- Arguments and results are passed in MsgPack without Lua-specific values:
  results are maps with string keys (as described for each function), range
  bounds are MsgPack arrays, uuids are strings. So a client in any language
  decodes them without Lua.
- The functions are called by name via IPROTO_CALL. The privileges to call
  them are described in "Privileges for sharding" in
  [documents](13888-builtin-sharding.md#documents).

The names of the functions and of the watcher key are working names and will be
clarified together with the rest of the public protocol.

### Privileges and connections

The privileges on the public API of shards, the `sharding` and
`sharding_monitor` roles, connections between cluster nodes (the sharding
user) and checking client privileges are described in "Privileges for
sharding" in [documents](13888-builtin-sharding.md#documents).

### Error codes

Errors are grouped by who handles them. The codes and payloads of shard errors
(the first group) are a part of the client protocol and are stable within
`IPROTO_FEATURE_SHARDING` (see [sharding feature in
IPROTO_ID](#sharding-feature-in-iproto_id)); the code names are working names.

Payload fields are passed as MP_ERROR fields (`IPROTO_FEATURE_ERROR_EXTENSION`),
so `IPROTO_FEATURE_SHARDING` requires support of this extension. Fields
containing ranges and hints are passed in the MsgPack formats of [range
filters](#serialization-of-range-filters) and
[hints](#hints-in-a-shard-response).

An error with the field `is_function_error = true` is raised by a user function
called by `box.sharding.call`, whatever its code is. The reactions below do not
apply to it: the client does not retry the call (see [calling a function under a
range reference](range_ref.md#calling-a-function-under-a-range-reference)).

#### Shard errors

Errors that clients (go-vshard-router, TDB, the Tarantool router) handle
programmatically:

| Code | When | Payload | Client reaction |
|------|------|---------|-----------------|
| `RANGE_IS_INACTIVE` | A write to a range that is inactive or [locked for writes](range_ref.md#writes-to-a-range-being-moved) on the shard (see [extension of shard methods](#extension-of-shard-methods)); the filter in `box_index_*` is not covered by the active ranges; `box.sharding.call` if at least one of its ranges is unavailable in the requested mode; a 2PC step over an inactive range. A range unknown to the shard is also considered inactive (and not ready). | `ranges` -- all inactive keys of the operation, `hints` -- the locations of their ranges known to the shard, `not_ready` -- the keys that are [not ready](#keys-that-are-not-ready-in-a-shard-response) | Update the locations by the hints (or through discovery if there is no hint) and retry at the new locations. Retry the keys from `not_ready` after a delay. |
| `SHARDING_NOT_BOOTSTRAPPED` | A request to the data of a space whose group is not bootstrapped (see [ranges bootstrap](#ranges-bootstrap)). | `range_group`, `space` -- if the request concerns a space | Retry within the request timeout: if the group is already bootstrapped, the replicaset has not applied the bootstrap transaction yet (see [ranges bootstrap](#ranges-bootstrap)). Otherwise the request ends by timeout with this error. |
| `RANGE_REF_NOT_FOUND` | Accessing session references by `ref_id` (`range_ref_extend`, `range_unref`, `box.sharding.call` with `opts.ref_id`) that were not taken, were dropped, expired, were already used by a call or belong to another session (see [references bound to a session](range_ref.md#references-bound-to-a-session)). | `ref_id` | Take the references again from the beginning, if the function has not been called on any shard yet. Otherwise the whole request fails. |
| `RANGE_REF_EXISTS` | `range_ref` with a `ref_id` that the session already has (see [references bound to a session](range_ref.md#references-bound-to-a-session)). | `ref_id` | A client error, do not retry with the same `ref_id`. |
| `SCHEMA_REVISION_MISMATCH` | The schema revision of the space in the request is less than the revision on the shard (or on the router for a client request), see [schema synchronization](#schema-synchronization). | `space`, `revision` -- the current revision | Wait for the new revision (a client decides whether to retry the request with the new schema) and retry. |
| `INVALID_RANGE_FILTER` | `IPROTO_RANGE_FILTER` or a range filter argument does not match the [format](#serialization-of-range-filters). A wrong type of a key part is `ER_KEY_PART_TYPE`. | -- | A client error, do not retry. |
| `NOT_ROUTER` | An IPROTO request to a sharded space without `IPROTO_SHARD` and `IPROTO_RANGE_FILTER` on an instance without the `router` role (see [implementation of the basic IPROTO requests](#implementation-of-the-basic-iproto-requests)). | `space` | A client error, do not retry: a request to a shard must contain `IPROTO_SHARD`, and a sharded request is sent to a router. |

#### Existing codes

The existing Tarantool codes are used in the following cases:

| Code | When |
|------|------|
| `ER_READONLY` | An RW reference or `box.sharding.call` in the `write` mode on an instance that is not the master (see [references on replicas](range_ref.md#references-on-replicas)). |
| `ER_KEY_PART_TYPE`, `ER_EXACT_MATCH` | An invalid sharding key, including the keys of a range filter for `ER_KEY_PART_TYPE` (see [invalid keys](#invalid-keys)). |
| `ER_ACCESS_DENIED` | No privileges (see "Privileges for sharding" in [documents](13888-builtin-sharding.md#documents)). |
| `ER_TIMEOUT` | The [request timeout](#request-timeout) expired, including waiting for a range. |
| `ER_DROP_RANGE_GROUP` | Dropping a colocation group that has spaces (see [lifetime of a group](range_group.md#lifetime-of-a-group)). A new code. |
| `ER_TUPLE_FOUND` | An INSERT, REPLACE or UPSERT whose primary key matches a tuple of another range on the shard, if the primary key does not contain the sharding key (see [primary key](#primary-key) and [extension of shard methods](#extension-of-shard-methods)). |
| `ER_UNSUPPORTED` | A SELECT through the router other than a get by the full primary key (see [SELECT](#select)). |
| `ER_UNSUPPORTED` | A get, UPDATE or DELETE by the primary key through the router, if the primary key does not contain the sharding key (see [SELECT](#select) and [INSERT, REPLACE, UPDATE, DELETE, UPSERT](#insert-replace-update-delete-upsert)). |
| `ER_UNSUPPORTED` | The operations of an UPDATE or UPSERT changing the fields of the sharding key (see [extension of shard methods](#extension-of-shard-methods)). |
| `ER_UNSUPPORTED` | A request through a router inside a transaction (see [transactions through a router](#transactions-through-a-router)). |
| `ER_UNSUPPORTED` | A query of the built-in SQL to a sharded space (see [built-in SQL](#built-in-sql)). |
| `ER_NO_SUCH_FUNCTION` | The `default_func` function of the sharding key is not defined on the router (see [sharding key derived from other fields](#sharding-key-derived-from-other-fields)). |
| `ER_MODIFY_SPACE`, `ER_ILLEGAL_PARAMS` | Invalid `type` and `sharding` options on creating or altering a space (`sharding` without `type = 'sharded'` or vice versa, no group, no field for a key part of the group, the type, nullability or collation of a field does not match the key part) or invalid group options (`key`, `ranges`). |

#### Errors of the Tarantool router

Errors of `router.space.<name>` and of the methods of
`router.range_group.<name>` (go-vshard-router has its own analogues):

| Code | When | Payload |
|------|------|---------|
| `NO_ROUTE_TO_RANGE` | The location of a range is unknown and did not become known before the timeout (an analogue of `NO_ROUTE_TO_BUCKET` in vshard). | `range_group`, `space` -- if the request concerns a space, `lo` and `hi` -- the bounds of the interval with an unknown location |
| `REPLICASET_UNAVAILABLE` | No instance of the needed replicaset is available in the needed mode (an analogue of `UNREACHABLE_REPLICASET` in vshard). | `replicaset_uuid` |
| `ATOMIC_BATCH_CROSSES_RANGES` | The keys of the operations of `atomic_batch` fall into different ranges (see [Lua only](#lua-only)). | `range_group`, `operation_index` -- the first operation whose key fell into another range |

#### Management errors

Errors of DDL, the bootstrap and the manual management of ranges. They are
handled by the operator, not by client code, but each situation has its own
code:

| Code | When | Payload |
|------|------|---------|
| `NOT_CHANCELLOR` | `:bootstrap`, `move_range`, `pin_range`, `unpin_range` or DDL through the router are called not on the chancellor. | `leader` -- the current chancellor, if known |
| `SHARDING_ALREADY_BOOTSTRAPPED` | A repeated `:bootstrap` of a group. | `range_group` |
| `SHARDING_CHECK_FAILED` | A check of `alter{type = 'sharded', sharding = ...}`, `:bootstrap` or `move_range` failed: a check of the replicasets, the requirements to the space (for example, there is no TREE index whose prefix is the sharding key on `move_range`), no suitable replicasets to place ranges. | `reason`, `space` -- if the check concerns a space, `replicaset_uuid` -- if the check concerns a replicaset |
| `NO_SUCH_RANGE` | `move_range`, `pin_range` or `unpin_range` with an id that is not in the routing map of the chancellor. Unlike a shard, the chancellor knows all ranges of the group, so it can distinguish a non-existent range. | `range_group`, `range_id` |
| `RANGE_IS_MOVING` | `move_range` or `pin_range` of a range that is being moved. | `range_group`, `range_id` |
| `RANGE_IS_PINNED` | `move_range` of a pinned range. | `range_group`, `range_id` |
| `BALANCER_IS_ACTIVE` | DDL of spaces of a bootstrapped group with the balancer enabled or with unfinished range moves (see "Rebalancer" in [documents](13888-builtin-sharding.md#documents)). | `moves` -- the number of unfinished moves |
| `INVALID_RANGE_DESTINATION` | The destination of `move_range` is absent from the configuration, has no `storage` role, is marked `shutdown` or already stores the range. | `replicaset`, `reason` |

Configuration errors (for example, a change of the `storage` role) are
configuration validation errors and have no IPROTO codes.

### Implementation of the basic IPROTO requests

A connector wants to make requests to sharded spaces through IPROTO requests
to a router.

For sharded spaces both kinds of SELECT make sense:

1. Accessing a sharded space taking into account all ranges (including
   non-local ones), that is, the same as accessing `router.space`.
2. Accessing a shard (the replicaset part of a sharded space), that is, the
   same as accessing `box.space`.

Working through IPROTO, the server must somehow understand which of these
requests is meant. For that an explicit flag can be added to the request body
telling whether the request wants to work through the router or through box.
The interesting question is the default value of the flag.

> If box is chosen by default, requests to sharded spaces work
> counterintuitively, since getting replicaset data is needed less often than
> making a sharded request. So the default must depend on whether the server
> can make sharded requests.

It is proposed to make the default depend on whether the node is a router:

- If the node is a router, a request without the `IPROTO_SHARD` flag (see
  below) is executed through `router.space`.
- Otherwise a request to a sharded space without the flag (SELECT and DML)
  fails with `NOT_ROUTER`. The node cannot execute a sharded request, and
  executing it over the replicaset part of the space would mean silently
  returning the data of one shard instead of the data of the whole space to
  the client or writing to a shard bypassing the routing. So a client that
  sent a sharded request to an instance without the `router` role (for
  example, due to a configuration error) gets an explicit error instead of an
  incomplete result. Requests to other spaces, IPROTO_CALL and IPROTO_EVAL, as
  well as accessing `box.space` from Lua on this instance, are not affected by
  the rule.

> Consequence: clients accessing spaces on storages directly by IPROTO
> (monitoring, administrative tools, `net.box` from the application code) get
> `NOT_ROUTER` after the space has become sharded unless they set
> `IPROTO_SHARD`. For vshard clusters it is a migration requirement (see
> "Upgrade from vshard" in [documents](13888-builtin-sharding.md#documents)).

So regular IPROTO_SELECT requests from connectors to a router take into account
all ranges of sharded spaces, not only local ones, because the node looks up
the space in router_space first.

To access a shard explicitly, the `IPROTO_SHARD` flag (a working name) is added
to the request body: a request with this flag is always executed over the
replicaset part of the space (like `box.space`), regardless of whether the node
is a router. A request with `IPROTO_RANGE_FILTER` (see [requests over a range
filter](#requests-over-a-range-filter)) is considered a request with this flag.

> A client that needs to write to a shard (the Tarantool router, TDB,
> go-vshard-router) must set `IPROTO_SHARD`. Write requests have no
> `IPROTO_RANGE_FILTER`, so without the flag a write to an instance whose
> replicaset has both the `storage` and `router` roles would be routed by the
> router again instead of being executed on the shard. On instances without
> the `router` role the flag is mandatory for any requests to sharded spaces
> (see above), so a client sets it in all requests to shards without checking
> the roles of the instance.

In `net.box` the flag is set by the `shard` request option (a working name).
The option is accepted by all methods of a space and an index that send IPROTO
SELECT and DML requests (`select`, `get`, `min`, `max`, `insert`, `replace`,
`update`, `delete`, `upsert`):

```lua
local conn = require('net.box').connect(uri)
-- Requests to the shard: the replicaset part of the space.
conn.space.customers:select({1}, {shard = true})
conn.space.customers:replace({1, 'alice'}, {shard = true})
```

The `IPROTO_SHARD` flag in a request to a space that is not sharded is ignored:
the request is executed over this space the same way as without the flag. So a
client can set the flag before the space becomes sharded, for example before
turning a space into a sharded one on the migration from vshard (see "Upgrade
from vshard" in [documents](13888-builtin-sharding.md#documents)). A server
without the sharding support skips the unknown key (see [sharding feature in
IPROTO_ID](#sharding-feature-in-iproto_id)) and executes the request over the
local space too.

It is proposed to support the basic IPROTO methods of working with a space for
sharded spaces.

In the final implementation the methods will be aware of possible balancing:
the user will not need to handle a range move themselves, instead they will
set a timeout during which the method is allowed to wait for the location of
the range to settle (see [request timeout](#request-timeout)).

Note that in the initial implementation a range will possibly be locked during a
move, but it is a detail that does not affect the semantics of the operations.
If a range is indeed locked during a move in the first implementation, the
implementation should wait for the range within the timeout and return the
corresponding error if it has not become available.

#### Request timeout

Regular SELECT and DML requests have no timeout now, so a router would not know
how long it can wait for a range or a new schema. So the timeout is passed
explicitly:

- In IPROTO -- by the existing `IPROTO_TIMEOUT` key, which is allowed in the
  body of SELECT and DML requests to sharded spaces.
- In Lua -- by the `timeout` option of the methods of `router.space.<name>`, the
  same as in the methods of `router.range_group.<name>`.

If the timeout is not set, the router uses the default one from its
configuration (a working name is `sharding.request_timeout`). So old connectors,
which do not send the key, work too.

The timeout limits the whole request on the router, including all the
[retries](#retries).

#### Transactions through a router

In the first implementation requests through a router cannot be a part of a
transaction: each of them is executed on its shard separately, so the user would
wrongly expect them to be atomic. The following fails with `ER_UNSUPPORTED`:

- a request to a sharded space through a router in an IPROTO stream with an
  active transaction;
- a call of a data method of `router.space.<name>` or
  `router.range_group.<name>` inside a transaction started by `box.begin()`.

The error does not roll back the transaction by itself, as with any statement
error.

Several operations with one sharding key can be executed atomically by
`atomic_batch` (see [Lua only](#lua-only)) or by a function called by `callrw`.
Transactions over several shards are described in "Cluster transactions" in
[documents](13888-builtin-sharding.md#documents).

Transactions over a shard (`box.space`, requests with `IPROTO_SHARD`) work as
usual.

#### Built-in SQL

The built-in SQL of Tarantool (`box.execute`, IPROTO_EXECUTE) works with the
local data of an instance. A query to a sharded space would silently read or
change the data of one shard, on a router too. It is the same problem
`NOT_ROUTER` solves for regular requests, so **SQL queries accessing sharded
spaces fail with `ER_UNSUPPORTED`** in the first implementation. SQL queries to
other spaces are not affected.

> Consequence: an application that works with a space by SQL on vshard storages
> has to stop doing it before the space is turned into a sharded one (see
> "Upgrade from vshard" in [documents](13888-builtin-sharding.md#documents)).

#### Schema synchronization

With the described implementation of DDL operations, after a DDL operation is
successfully written to the journal of the chancellery, some replicasets may
not have applied this transaction yet, so they do not see the latest schema
changes. This leads to the following races.

Suppose there are several client services accessing routers. Some clients use
router A, and some use router B.

1. A client adds a field to a cluster space and gets OK.
2. The client notifies all its instances that the field is added and the new
   code writing this field to Tarantool can be used.
3. Some services working with router B get errors because router B does not
   see this DDL operation yet.

A similar situation is possible with one router, when a request to a sharded
table, for example an insert, logically goes to a shard where some DDL
operation is not visible yet:

1. The router widens the type of a field from int8 to int16.
2. A client sends a record with a field exceeding int8.
3. The record goes to a replicaset where the field type is not widened yet.
4. The record is inserted into an int8 field and is truncated as a result.

The `fetch_latest_metadata` flag of crud is considered obsolete and is not
moved to the core: it is unclear when it should be enabled and disabled in
general, and it reduces the performance of operations.

Schema revisions are used instead:

- The schema revision of a sharded space is the CSN of the last DDL transaction
  of the cluster journal that changed the space or its indexes, including the
  transaction bootstrapping its group (see
  [cluster_replication.md](cluster_replication.md)). The revision is set for
  each space separately, so DDL of one space does not reject requests to others.
  The CSN grows monotonically in the cluster journal, so revisions are
  comparable between nodes.
- A client can send the revision of the space it saw when building the request
  in a new request field (the working name is `IPROTO_SPACE_REVISION`, by
  analogy with the local `IPROTO_SCHEMA_VERSION`). The router returns the
  revision of the space in the response, so the client learns it from any
  response.
  - If the revision on the router is greater than the sent one, the router
    rejects the request with `SCHEMA_REVISION_MISMATCH` with the current
    revision: the client decides whether to retry the request with the new
    schema.
  - If the revision on the router is less than the sent one, the router waits
    until the DDL reaches it through the cluster journal (within the request
    timeout) and then executes the request.
- The router always attaches its revision of the space to a request to a
  shard. The shard checks it the same way: if its revision is less, it waits
  for the DDL to be applied within the timeout; if greater, it rejects the
  request with `SCHEMA_REVISION_MISMATCH`. If the client did not send a
  revision, the router waits for the new revision and retries the request
  itself. If the client sent a revision, the router does not retry the request
  with the new schema, but returns `SCHEMA_REVISION_MISMATCH` with the new
  revision to the client: the client decides whether to retry with the new
  schema, as on a revision mismatch on the router. So the request is executed
  on the shard exactly with the schema with which the router (and the client,
  if it sent a revision) built it.

In the example with widening a field type, the shard that has not applied the
DDL yet gets a request with a revision greater than its own and waits for the
DDL to be applied before inserting the record, so the record is not truncated.

The revision check on a shard guarantees consistency only for a request to one
shard. If an operation touches several shards, some of them may execute it
with one schema and others with another (for example, if DDL happened between
the requests to different shards). So in the first implementation all
operations of the core over the data of sharded spaces that depend on the
schema touch exactly one shard (see [SELECT](#select) and [INSERT, REPLACE,
UPDATE, DELETE, UPSERT](#insert-replace-update-delete-upsert)), and operations
over several shards that depend on the schema are not supported.

External components that implement operations over several shards themselves
(TDB, CRUD) can attach a revision to each request to a shard
(`IPROTO_SPACE_REVISION` in requests with `IPROTO_RANGE_FILTER`); the
consistency of the schema between requests to different shards is their
responsibility at the first stage.

#### SELECT

In the first implementation a SELECT over a sharded space through a router is
supported only as a get by the full primary key (`get`, or a SELECT by the
primary index with the `EQ` iterator and a full key), if the primary key
contains the sharding key (see [primary key](#primary-key)). Such a request
touches exactly one shard (see [schema
synchronization](#schema-synchronization)). Other SELECTs (by secondary
indexes, by a partial key, with other iterators, without a key, or by the
primary key without the sharding key) fail with `ER_UNSUPPORTED`. Such data is
read by `map_callrw` (see [Lua only](#lua-only)) or on shards directly.

It is proposed to eventually support an API similar to crud.select, which
allows filtering on storages next to the data and merging the results received
from different storages.

> When SELECTs touching several shards appear, they will have to provide the
> logical guarantee that each range is processed once:
>
> - If a range moves during a SELECT, it is processed once.
> - If a range is split during a SELECT, it must be processed either before
>   the split, or each of the resulting ranges must be processed (and so on
>   recursively if the ranges resulting from the split are split).
>
> A SELECT of the first implementation touches one range on one shard, so the
> guarantee holds for it trivially.

#### INSERT, REPLACE, UPDATE, DELETE, UPSERT

An operation with one key in a sharded space: INSERT, REPLACE and UPSERT of
one tuple (the shard is determined by the sharding key of the tuple after the
format defaults are applied, see [sharding key derived from other
fields](#sharding-key-derived-from-other-fields)), UPDATE and DELETE only by
the full primary key, if it contains the sharding key. Each operation touches
exactly one shard. UPDATE and DELETE by secondary indexes or by a primary key
without the sharding key fail with `ER_UNSUPPORTED`.

The core handles a move of the range on which the operation is executed.

#### Retries

The router retries requests by the same rules as vshard:

- Requests to the master (writes, `callrw`, `atomic_batch`) are retried only if
  the shard has reported that the request was not executed: the range is not
  available (`RANGE_IS_INACTIVE`) or the instance is not the master
  (`ER_READONLY`). `SCHEMA_REVISION_MISMATCH` and `SHARDING_NOT_BOOTSTRAPPED`
  are handled the same way (see [schema
  synchronization](#schema-synchronization) and [ranges
  bootstrap](#ranges-bootstrap)).
- **Other errors, including a timeout and a connection loss, are returned to the
  user, and the request may have been executed**. The router does not know it,
  and a retry could execute the request twice: for example, an UPDATE with the
  `+` operation would be applied again.
- `callro` / `callbro` / `callre` / `callbre` are retried in the same cases and
  also after a timeout of an attempt, on another instance if there is one.

The retries of `map_callrw` are described in [Lua only](#lua-only).

#### Lua only

There are also methods available only through Lua. At later stages some of
them may need specialized IPROTO requests.

The methods that work with the data of a specific space remain methods of
`router.space.<name>`:

- truncate -- a cluster DDL (see [DDL](#ddl));
- len.

The methods that address ranges rather than a space (function calls and an
atomic batch over several spaces) are methods of the colocation group
`router.range_group.<name>` (see [range_group.md](range_group.md)): ranges,
the sharding key and references belong to the group, and a function or a
batch can work with any spaces of the group.

- callro / callrw / callbro / callre / callbre -- a function call by the
  sharding key of the group, touches one shard;
- map_callrw -- a function call on all shards storing ranges of the group;
- atomic_batch -- several operations over the spaces of the group in one
  transaction on one shard.

```lua
-- Call `func(unpack(args))` on the shard storing the range, under a ref
-- on the range (see box.sharding.call). The mode and the instance
-- selection follow vshard: callro / callbro / callre / callbre read on
-- a replica (with or without balancing / fallback to the master),
-- callrw writes on the master.
--
-- opts.key     -- full sharding key of the group, mandatory.
-- opts.timeout -- request timeout.
router.range_group.<name>:callrw(func, args, opts)
router.range_group.<name>:callro(func, args, opts)

-- Call `func(unpack(args))` once on the master of every shard storing
-- ranges of the group, under RW refs on all the ranges of the group taken
-- in advance. The function gets the keys to process by
-- box.sharding.range_filter().
-- Returns a map {replicaset_uuid = results}.
--
-- opts.timeout -- timeout of the whole request, including taking the refs.
--                 The refs get the rest of it as their deadline.
router.range_group.<name>:map_callrw(func, args, opts)

-- Execute operations on spaces of the group in one transaction on the
-- master of the range storing their keys, see below.
router.range_group.<name>:atomic_batch(operations, opts)
```

`map_callrw` and `len` touch several shards but do not depend on the schema: the
router does not interpret the data by the space format (`map_callrw` calls a
user function, which is responsible for working with the schema itself, `len`
returns the number of tuples), so they do not need schema synchronization.

`pairs`, `min` and `max` over a sharded space touch several shards and depend
on the schema (the key order of the index, merging the results), so they are
not a part of the first implementation.

`len` is implemented inside the router via `box.sharding.call`: the router
calls, on the master of each shard in the `write` mode with `opts.range_filter`
(the keys located on this shard by the routing map), a function returning `len`
over this filter. If some of the keys are unavailable, nothing is counted on
this shard: the router repeats the call there without them and counts them at
their new locations after the routing map is updated. The results are summed. RW
references guarantee that a range does not start moving during the counting, so
each key is counted exactly once.

`map_callrw` is executed in two stages, like in vshard:

1. Ref. The router takes RW [session
   references](range_ref.md#references-bound-to-a-session) on all shards storing
   ranges of the group. The unavailable keys are retried after the routing map
   is updated. If they are now on a shard that already holds references of this
   call, they are added by `range_ref_extend`. If the references on some shard
   are lost (`RANGE_REF_NOT_FOUND`), the router drops all of them and starts the
   stage again within the request timeout.
2. Map. When the references cover the whole key space, the router calls the
   function on each shard via `box.sharding.call` with `opts.ref_id`. The shard
   drops the references when the function finishes.

So the function is not called until all ranges are available, and it is called
once on each shard, so the results of a replicaset are not split between several
calls. If a call fails on some shard in the second stage, the whole request
fails and is not retried by the router: the function can have side effects. On
any error the router drops the references on the shards where the function has
not been called.

The function must process only the keys of `box.sharding.range_filter()` (see
[calling a function under a range
reference](range_ref.md#calling-a-function-under-a-range-reference)): otherwise
it can process a range that was referenced on another shard and moved here
later.

> For a space migrated from vshard each range contains a single `bucket_id`, so
> the filter is a list of buckets to process.

Unlike vshard, where `map_callrw` blocks moves of all buckets, references are
taken only on the ranges of the group, so the call does not delay moves of
ranges of other groups.

`atomic_batch` is similar to `crud.atomic_batch`: an ordered list of `get`,
`insert`, `replace`, `update`, `upsert`, `delete` operations (each has `type`,
`space` and, depending on the type, `key`, `tuple` and `operations`) is
executed in one transaction:

- All spaces of the operations must belong to the group, otherwise the batch
  fails with `ER_ILLEGAL_PARAMS` before it is sent to a shard.
- The router computes the sharding key of each operation from the sharding
  key fields of its space (from `key` or `tuple`). An operation by a key (`get`,
  `update`, `delete`) on a space whose primary key does not contain the
  sharding key fails the batch with `ER_ILLEGAL_PARAMS`. All keys must fall
  into one range by the routing map of the router, otherwise the batch fails
  with `ATOMIC_BATCH_CROSSES_RANGES` before it is sent to a shard. Range
  bounds are not visible to the user, so only operations with the same
  sharding key are guaranteed to fall into one range (as in crud, where all
  operations must fall into one bucket).
- The router sends the batch to the master of the shard storing the range,
  together with the schema revisions of all spaces of the batch (see [schema
  synchronization](#schema-synchronization)). The shard takes an RW reference on
  the range (like `box.sharding.call`), checks that the sharding key of each
  operation belongs to the range and executes the operations in one transaction.
  If the range has moved, the batch fails with `RANGE_IS_INACTIVE`, and the
  router retries it as a regular write request.
- The privileges on the operations are checked for the calling user, as for
  regular requests to spaces.
- An error of any operation rolls back the whole batch, the error contains the
  number of the operation.

As in crud, a batch is always executed on the master, including when it
consists only of `get`.

`count` and the other CRUD methods not listed above are not a part of the
first implementation: moving the whole CRUD is not required at this stage (see
"Implementation stages" in [documents](13888-builtin-sharding.md#documents)).

#### CRUD methods not added

The CRUD methods that are eventually not proposed to be added to the core for
various reasons:

- locate -- the method determines in which engine (memtx or vinyl) the cooler
  module currently stores a tuple. It can be a part of TDB directly.
- storage_call / storage_call_many -- `crud.storage_call` calls a function on
  the master storing a bucket, set explicitly or computed by the key of a space.
  It is covered by `router.range_group.<name>:callrw` with `opts.key`, which
  also takes an RW reference on the range for the duration of the call.
  `storage_call_many` (calls with different keys, in parallel over shards) can
  be expressed by the application with several parallel `callrw`; a separate
  method can be added later if needed.

## Ideas for the next stages

### Regenerating the primary key on a move

In [APPEND_ONLY analytics](#append_only-analytics) the primary key is
generated from replicaset sequences. The following would remove the need to
make the generated key unique over the cluster:

- Allow choosing a local sequence as the primary key.
- Allow regenerating the primary key on a range move.

There are no primary key conflicts on moves thanks to the regeneration. Such a
scenario *may be needed in the future*, but it is not required in the *initial
version* of sharding, so it is described only at a high level.
