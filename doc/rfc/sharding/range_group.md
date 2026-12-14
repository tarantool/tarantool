# Colocation groups

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

Ranges belong to a colocation group (`box.range_group`) -- a separate cluster
object that defines the sharding key (the names, types and collations of its
parts) and the initial split. Each sharded space belongs to exactly one group;
spaces of one group share ranges, which are moved atomically for all spaces of
the group. It gives local transactions and locality of reads by one sharding
key. The document describes the group API, the lifetime of a group and the
bootstrap of the ranges of a group.

## Colocation

The ranges of some spaces need to be stored at the same physical location. It
is needed for:

- Working with them in local transactions (which are in theory faster than
  cluster ones).
- Locality of reads.

For that ranges belong not to a space, but to a colocation group
(`range_group`), to which a space explicitly belongs from its creation. Spaces
of one group share ranges, the statistics of the ranges is aggregated, and they
are split and moved together. No restrictions are imposed on the placement of
ranges of spaces of different groups. A space that does not need to be
colocated with others forms a group of one space.

A group is a separate object rather than a property of the first space of the
group: the configuration of a group (the sharding key, the initial split, in
the future -- the balancing settings of the group) does not belong to any
single space, and the lifetime of a group is not bound to the lifetime of a
space.

The sharding key is defined by the group: the key parts have names, types and
collations, and each space of the group must have a field with the same type
and collation in its format for each key part. So range bounds are interpreted
the same way for all spaces of the group. The fields are named as the key parts
by default, but a space can set them explicitly: for example, `users` is
sharded by `id`, and `orders` of the same group by `user_id` (see [the API of
sharded spaces](sharded_spaces.md#api)).

A range move is atomic for the whole group: on the sender, writes to all spaces
of the group by the range stop at once, and on the receiver the range becomes
active at once with the rows of all spaces of the group. So a transaction
touching the same range of spaces of a group can always be executed locally.

## API

A group is created by cluster DDL (on the chancellor):

```lua
box.schema.range_group.create('customers', {
    -- Sharding key parts: name, type and (for strings) collation.
    key = {
        {name = 'customer_id', type = 'unsigned'},
    },
    -- Initial split, see "Initial split" in sharded_spaces.md.
    ranges = {count = 16},
})
```

Options:

- `key` -- the array of the sharding key parts in the comparison order. Each
  part is set as `{name = <string>, type = <string>, collation = <string>}` or
  shortly as `{<name>, <type>}`. The type must be supported (see [data
  types](sharded_spaces.md#data-types-of-the-sharding-key)), `collation` -- only
  for string parts (see [strings](sharded_spaces.md#strings)). The names
  define the default mapping of the key parts to the fields of a space (see
  [the API of sharded spaces](sharded_spaces.md#api)). Mandatory.
- `ranges` -- the initial split (see [the API of sharded
  spaces](sharded_spaces.md#api)). One range by default.
- `if_not_exists` -- as in `box.schema.space.create`.

`key` and `ranges` are fixed on creation and do not change. A group has no
other settings in the first implementation; the group object leaves room for
settings that belong to the group rather than to a space (for example, the
balancing settings or the split policy of the group), they can be added later
via `alter`.

A space is put into a group by the `sharding.group` option on creation
(together with the mandatory `type = 'sharded'` option, see [the API of
sharded spaces](sharded_spaces.md#api)):

```lua
box.schema.space.create('customers', {
    format = {
        {'customer_id', 'unsigned'},
        {'name', 'string'},
    },
    type = 'sharded',
    sharding = {group = 'customers'},
})
box.space.customers:create_index('pk', {parts = {'customer_id'}})

box.schema.space.create('orders', {
    format = {
        {'customer_id', 'unsigned'},
        {'order_id', 'unsigned'},
        {'amount', 'decimal'},
    },
    type = 'sharded',
    sharding = {group = 'customers'},
})
box.space.orders:create_index('pk', {
    parts = {'customer_id', 'order_id'},
})

-- Create the ranges of the group, see "Group bootstrap".
box.range_group.customers:bootstrap()
```

A group is available as `box.range_group.<name>` and `box.range_group[<id>]`:

```lua
tarantool> box.range_group.customers
---
- id: 3
  name: customers
  key:
  - {name: customer_id, type: unsigned}
  ranges: {count: 16}
  is_bootstrapped: true
  spaces: [customers, orders]
...
```

`spaces` lists the names of all spaces of the group in the order of space ids.

Methods of a group:

- `:bootstrap(opts)` -- the bootstrap of the ranges of the group (see [group
  bootstrap](#group-bootstrap)).
- `:rename(new_name)` -- renaming the group.
- `:drop()` -- dropping the group (see [lifetime of a
  group](#lifetime-of-a-group)).
- `:move_range`, `:pin_range`, `:unpin_range` -- manual management of ranges
  (see "Rebalancer" in [documents](13888-builtin-sharding.md#documents)).
- `:ranges_info(opts)` -- the state of the ranges of the group stored on the
  instance: ref counters, locks, waiting moves (see [state of
  ranges](range_ref.md#state-of-ranges)).

A group is also available from any of its spaces as
`box.space.<name>.range_group` (see [the API of sharded
spaces](sharded_spaces.md#api)). The group of a space is not changed by
`alter`, and a group with spaces cannot be dropped, so the group object stays
valid while the space exists.

On a router a group also has methods that address ranges rather than a space:
`callro` / `callrw` / `callbro` / `callre` / `callbre`, `map_callro` /
`map_callrw` and `atomic_batch` (see [Lua only](sharded_spaces.md#lua-only)).

A group is available through the router the same way:
`router.schema.range_group.create` and `router.range_group.<name>` with the
same methods (see [the API of sharded spaces](sharded_spaces.md#api)).

The metadata of groups is stored in the cluster system space `_range_group`
(`{id, owner, name, key, opts}`, where `opts` contains `ranges` and the
bootstrapped flag), which is distributed through the cluster journal like the
other metadata of cluster objects. A space refers to its group by id in the
`sharding` option in `_space`.

Creating a group requires the `create` privilege on `range_group`, and creating
a space in a group requires being the owner of the group or having the `usage`
privilege on it (see "Privileges for sharding" in
[documents](13888-builtin-sharding.md#documents)).

## Lifetime of a group

A group exists until it is dropped explicitly. Dropping a space does not affect
the group. Dropping a group that has spaces fails with `ER_DROP_RANGE_GROUP`.
Dropping an empty group drops the metadata of its ranges and the routing map of
the group on routers. Dropping a bootstrapped group is DDL of a bootstrapped
group: its ranges (even without data) can be moved, so it is executed with the
balancer disabled and without unfinished moves, otherwise it fails with
`BALANCER_IS_ACTIVE` (see "Rebalancer" in
[documents](13888-builtin-sharding.md#documents)).

A group can be created and bootstrapped before it has spaces: its ranges exist
without data and are placed by the balancer as usual.

The id of a group is allocated from a separate cluster counter and is not
reused after the group is dropped. Discovery records contain the group id, and
a discovery source (for example, a lagging one) can return an outdated record
of a dropped group; if the id was reused, such a record could get into the
routing map of a new group.

## Group bootstrap

The group bootstrap creates its ranges and is a DDL transaction of the cluster
journal (see [ranges bootstrap](sharded_spaces.md#ranges-bootstrap)). It does
not depend on the spaces of the group: a group can be bootstrapped both before
and after its spaces are created. The bootstrap from the vshard layout
(`from_vshard = true`) is a group bootstrap too (see "Upgrade from vshard" in
[documents](13888-builtin-sharding.md#documents)).

The methods working with the data of the spaces of a group are available when
the group is bootstrapped, otherwise they fail with
`SHARDING_NOT_BOOTSTRAPPED`. A space created in a bootstrapped group is
available at once.
