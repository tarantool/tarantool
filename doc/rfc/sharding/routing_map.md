# Routing map

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

The routing map is the mapping of the ranges of a colocation group to
replicasets maintained by routers and the chancellor. A thread-safe C API is
introduced to read the routing map from other threads (for example, from the
Rust code of TDB): snapshots (views), looking up ranges by a key and by key
intervals, waiting for updates, hints about range locations, range epochs. The
document describes revisions, discovery, the protocol of updating the routing
map between shards and a router, and the Lua API.

## Overview

Each colocation group (`range_group`, see [range_group.md](range_group.md)) has
its own routing map on a router. It stores for each range:

- range_id -- the numeric identifier of the range;
- the bounds `[lo, hi)`, each of which can be infinite;
- the replicaset storing the range according to the latest data known to the
  router (or a flag that the location is unknown, for example, until the
  initial discovery is finished).

The routing map is updated by the core: shards notify the router about changes
of their ranges (a move, a split, a merge).

The SQL engine of TDB needs read access to the routing map from Rust code. It
is proposed to add a thread-safe C API for that.

A thread calling the functions of this RFC marked as callable from any thread
(the routing map API, `range_set_*`, the decoding of hints) must be a cord: the
functions report errors via diag and may allocate results on the region, which
belong to a cord. For external threads (for example, the threads of the TDB
runtime) the module API gets functions initializing the calling thread as a cord
and releasing it (the working names are `tnt_cord_init()` and
`tnt_cord_destroy()`).

The caller only reads the routing map and can pass location hints received from
shards (see [hints](#hints)).

Routing maps are updated in one thread of the router (hereafter the routing map
thread; it can be tx, which will be clarified at the implementation stage):
updates come from shards over the network (notifications about range changes,
discovery, hints). For simplicity tx can be used, it is not required in
principle (for example, go-vshard-router maintains the map from a separate
process), but can simplify the first implementation. For generality let us
assume it is a thread separate from tx.

The thread keeps its own connections to the shards. From tx it needs only the
cluster configuration (the list of replicasets and their URIs) and DDL
(creating and dropping colocation groups), which can be passed to it via cbus.

Two structures are introduced, their content will be clarified at the
implementation stage:

```C
struct routing_map;
struct routing_map_view;
```

### Revisions

The routing map has a monotonically growing revision. It is increased on each
change visible through the API: a change of a range location, a range
appearing or disappearing (a split, a merge). Several changes applied at once
increase the revision once.

The revision answers only the question "has the routing map changed" and is
used for:

- Waiting for updates: a snapshot knows its revision, and subscribers get the
  new one (see [waiting for an update](#waiting-for-an-update)), so the
  condition "the routing map has changed after this snapshot" is checked
  without requirements on the order of the caller's actions.
- A cheap check whether cached routing decisions are up to date (for example,
  the split of a scan by replicasets for a prepared statement): it is enough to
  compare the revision with the current one via `routing_map_revision()`.
- Observability and debugging.

The revision is local to the routing map on the given router: its values cannot
be compared between routers or between different routing maps, and it does not
order events in the cluster. Range epochs are responsible for that (see [range
epochs](#range-epochs)): they decide whether to apply a range update, and the
caller uses them to find out whether a specific range has changed.

### Routing map view

A typical scenario of executing a cluster SQL query in TDB needs several
accesses to the routing map in a row: find the ranges of a scan, group them by
replicasets, remember the revision. If the current routing map is always read,
it can change between these accesses: for example, after a split some ranges
are found in the old version and some in the new one, and their revisions
cannot be matched.

So reads are done through an immutable snapshot (view) of the routing map:

```C
/**
 * Return a reference to the routing map of the range group. The
 * reference must be released with routing_map_unref(). Can be called
 * only from tx, since the group is looked up in the schema. The
 * reference can be passed to and used from other threads.
 *
 * Returns NULL and sets diag if there's no such range group or the
 * current instance keeps no routing maps: it is neither a router nor
 * the chancellor (which keeps them for the balancer).
 */
struct routing_map *
routing_map_by_group(uint32_t group_id);

/**
 * The same as routing_map_by_group() for the range group of the sharded
 * space. Spaces of one range group share the same map. Can be called
 * only from tx. Returns NULL and sets diag if the space isn't sharded.
 */
struct routing_map *
routing_map_by_space(uint32_t space_id);

/**
 * Release a reference returned by routing_map_by_group() or
 * routing_map_by_space(). The map is freed when the range group is
 * dropped and the last reference is released. Can be called from any
 * thread.
 */
void
routing_map_unref(struct routing_map *map);

/** Current revision of the map. Cheap, can be called from any thread. */
uint64_t
routing_map_revision(const struct routing_map *map);

/**
 * Acquire an immutable snapshot of the current map state. The snapshot
 * never changes and stays valid until released, even if the map itself
 * is updated in the meantime.
 */
struct routing_map_view *
routing_map_view_acquire(struct routing_map *map);

void
routing_map_view_release(struct routing_map_view *view);

/** Revision the snapshot corresponds to. */
uint64_t
routing_map_view_revision(const struct routing_map_view *view);
```

The implementation can be RCU-like: an update creates a new version and
atomically replaces the pointer, and the old version is freed when no snapshots
of it are left. Then reading takes no locks and does not interfere with
updates.

A pointer to `struct routing_map` is stored in other threads (for example, in
TDB), so the routing map is freed not when the group is dropped, but when the
last reference is released (`routing_map_unref`). After the group is dropped,
the routing map is marked dropped, and until it is freed:

- `routing_map_view_acquire` returns an empty snapshot (without ranges);
- `routing_map_subscribe` calls the callback with `is_dropped = true` at once;
- `routing_map_hint` ignores hints.

Group ids are not reused (see [lifetime of a
group](range_group.md#lifetime-of-a-group)), so `routing_map_by_group` with the
id of a dropped group never returns the routing map of another group. Space ids
are reused: if a space is dropped and a new space gets its id,
`routing_map_by_space` returns the routing map of the group of the new space.

### Range lookup

```C
/** Location of a range. Pointers are valid while the view is held. */
struct routing_range {
    uint64_t id;
    /** Lower bound (MsgPack array), NULL means -inf. */
    const char *lo;
    const char *lo_end;
    /** Upper bound (MsgPack array), NULL means +inf. */
    const char *hi;
    const char *hi_end;
    /** Replicaset uuid, NULL if the location is unknown. */
    const char *replicaset_uuid;
    uint32_t replicaset_uuid_len;
    /** Range epoch known to the router, see "Range epochs". */
    uint64_t epoch;
};

/** Number of ranges in the snapshot. */
size_t
routing_map_view_range_count(const struct routing_map_view *view);

/**
 * Find the range storing the given full sharding key (MsgPack array).
 * Returns -1 and sets diag on a malformed key.
 */
int
routing_map_view_find_by_key(const struct routing_map_view *view,
                             const char *key, const char *key_end,
                             struct routing_range *range);

/**
 * Find the range by its id. Returns false if there is no such range in
 * the snapshot (e.g. it was split or merged).
 */
bool
routing_map_view_find_by_id(const struct routing_map_view *view,
                            uint64_t range_id, struct routing_range *range);
```

Keys and range bounds are passed as MsgPack arrays of the sharding key parts
together with a pointer to the end, as in `box_index_iterator` and the other
`box_index_*`.

Input keys are built by the caller, not by the core: for example, for
`SELECT * FROM t WHERE 20 < age AND age < 25` the SQL engine builds the lower
bound `[20]` and the upper bound `[25]`. So the routing map verifies the passed
keys (the MsgPack does not go beyond `*_end`, the part types match the sharding
key) and returns an error on an invalid key.

The bounds in `struct routing_range` are returned with `*_end` too: this way it
is convenient to pass them to Rust code as slices and back to
`routing_map_view_split` when a request is retried.

Requirements on the completeness of keys:

- The range bounds in the routing map are always full sharding keys (or
  infinity).
- The argument of `routing_map_view_find_by_key` must be a full key, otherwise
  an error is returned.
- The interval bounds of the iterator and of `routing_map_view_split` can be
  partial keys (prefixes of the sharding key).

An infinite bound is represented by `NULL`, not by an empty array: in the
arguments of the iterator and of `routing_map_view_split` an empty array would
be indistinguishable from a partial key of zero length.

Keys are compared with the key_def of the sharding key of the group (see [the
group API](range_group.md#api)). The keys of all spaces of a group have the
same parts, so the routing map of a group can compare the keys of any of its
spaces.

Scans need to iterate over the ranges intersecting an interval of keys. The
keys of the interval can be partial.

An interval is set by two bounds, each marked as included in the interval or
not.

> A half-open interval `[lo, hi)` is not enough, because for a predicate on a
> prefix of a composite sharding key the upper bound must be the key following
> all keys with this prefix, and such a key cannot be built for strings.

```C
/** A bound of a key interval. */
struct routing_map_bound {
    /** MsgPack array, possibly a partial key. NULL means infinity. */
    const char *key;
    const char *key_end;
    /** Whether keys equal to `key` belong to the interval. */
    bool is_inclusive;
};
```

Keys are compared by the [key comparison
rules](sharded_spaces.md#key-comparison-rules). A partial key is compared the
same way as partial keys in Tarantool: it is equal to any key it is a prefix
of. So an inclusive lower bound `[x]` means "all keys starting with `x` or
greater", and an inclusive upper bound means "all keys starting with `x` or
less". Examples for the sharding key `(region, customer_id)` and for the key
`(age)`:

| Predicate                    | Lower bound             | Upper bound             |
|------------------------------|-------------------------|-------------------------|
| `region = 'eu'`              | `['eu']`, inclusive     | `['eu']`, inclusive     |
| `'eu' <= region < 'us'`      | `['eu']`, inclusive     | `['us']`, exclusive     |
| `20 < age AND age < 25`      | `[20]`, exclusive       | `[25]`, exclusive       |
| `age >= 20`                  | `[20]`, inclusive       | `NULL`                  |

If a predicate sets the full sharding key by equality (`region = 'eu' AND
customer_id = 42`), an interval is not needed: the range can be found by
`routing_map_view_find_by_key`.

```C
struct routing_map_iterator;

/**
 * Iterate over ranges intersecting the interval between `lo` and `hi`
 * in key order. The iterator must not outlive the view. Returns NULL
 * and sets diag on a malformed bound.
 */
struct routing_map_iterator *
routing_map_view_iterator(const struct routing_map_view *view,
                          const struct routing_map_bound *lo,
                          const struct routing_map_bound *hi);

/** Returns false at the end. */
bool
routing_map_iterator_next(struct routing_map_iterator *it,
                          struct routing_range *range);

void
routing_map_iterator_delete(struct routing_map_iterator *it);
```

Step (3) of [extension of shard
methods](sharded_spaces.md#extension-of-shard-methods): get the list of
replicasets and the subset of ranges of each. It can be built from the
iterator, but since it is the main scenario and the result is passed to the
shard methods as `range_set` directly, a helper function is proposed:

```C
/** A replicaset and the ranges of a scan located on it. */
struct routing_map_part {
    const char *replicaset_uuid;
    uint32_t replicaset_uuid_len;
    struct range_set *ranges;
};

/**
 * Split ranges intersecting the interval between `lo` and `hi` by
 * replicasets. Ranges with unknown location are written to `unknown`, a
 * set created by the caller (may be NULL if the caller treats them as an
 * error). The parts, including their range sets, are allocated on the
 * region of the calling cord and are valid until the caller truncates
 * the region; the range sets must not be deleted with
 * range_set_delete(). `replicaset_uuid` of a part points into the view
 * and is valid while the view is held.
 */
int
routing_map_view_split(const struct routing_map_view *view,
                       const struct routing_map_bound *lo,
                       const struct routing_map_bound *hi,
                       struct routing_map_part **parts, size_t *part_count,
                       struct range_set *unknown);
```

### Waiting for an update

The scenario: the engine got the locations of ranges from a snapshot, sent
requests to the shards, and some shards returned ranges that are not active on
them (see `box_active_range_set`): the range has moved or is moving. The engine
needs to wait until the router learns the new location and to retry the
request over these ranges.

The API can be called from the own runtime of TDB. Blocking waiting does not
suit it: each waiting request would occupy a thread (for example, from
`spawn_blocking`) until the timeout.

A file descriptor (eventfd) that can be registered in an event loop is
inconvenient too: the eventfd counter is consumed by whoever reads it first, so
with several waiters a separate task distributing notifications to the others
is needed anyway.

It is convenient to allow subscribing to revision changes and to implement the
waiting on the caller's side.

```C
/**
 * Called when the map revision changes, see routing_map_subscribe().
 * `revision` is the new revision, `is_dropped` is true if the map was
 * dropped (it's the last call for the subscription then).
 */
typedef void
(*routing_map_update_f)(void *ctx, uint64_t revision, bool is_dropped);

struct routing_map_subscription;

/**
 * Subscribe to revision changes of the map. Can be called from any
 * thread.
 *
 * The callback is called in the routing map thread. It must be cheap
 * and must not block, yield, raise errors or call the routing map API
 * (in particular, routing_map_unsubscribe()): it delays updates of all
 * the maps.
 *
 * Several revision bumps may be coalesced into a single call. When the
 * callback is called with `revision`, routing_map_view_acquire() already
 * returns a view with at least that revision.
 */
struct routing_map_subscription *
routing_map_subscribe(struct routing_map *map, routing_map_update_f cb,
                      void *ctx);

/**
 * Cancel the subscription. Can be called from any thread. After return
 * the callback is not running and won't be called again, so `ctx` can
 * be freed.
 */
void
routing_map_unsubscribe(struct routing_map_subscription *sub);
```

The guarantees of the core:

- Order. A new version of the routing map is published before the callback is
  called. Otherwise a woken request could take the old snapshot and fall asleep
  again.
- Unsubscribing from another thread. `routing_map_unsubscribe` is synchronized
  with the callback calls (for example, by a mutex on the list of
  subscribers), so `ctx` can be freed after it returns. The callback cannot
  unsubscribe itself: it would lead to a deadlock.
- Dropping the routing map (dropping the colocation group). The callback is
  called the last time with `is_dropped = true`, so that waiting requests fail
  instead of hanging until the timeout.
- Granularity. A subscription is made to the whole routing map, not to single
  ranges: range ids change on splits and merges, and the needed ranges are
  checked by a snapshot after the wakeup anyway (see below).

TDB needs one subscription per routing map, whose callback updates a
`tokio::sync::watch`, and requests wait on it. The core does constant work per
update regardless of the number of waiting requests, and tokio distributes the
notifications: a `Waker` can be called from any thread.

```rust
// somewhere in TDB:
struct RevisionState {
    revision: u64,
    is_dropped: bool,
}

extern "C" fn on_update(ctx: *mut c_void, revision: u64, is_dropped: bool) {
    let tx = unsafe { &*(ctx as *const watch::Sender<RevisionState>) };
    // Doesn't block: just stores the value and wakes the receivers.
    tx.send_replace(RevisionState { revision, is_dropped });
}
```

> The subscription must be made before reading the initial revision: first
> `routing_map_subscribe`, then `watch` is initialized with
> `routing_map_revision()`. In the reverse order an update between reading the
> revision and subscribing would be lost. After that no notifications are lost:
> `watch` keeps the latest value, so it does not matter whether an update came
> before or after the request started waiting.

> If waiting from a tx fiber is needed, no separate API is required: a separate
> subscription is enough. The callback is not called in tx, so it cannot signal
> a `fiber_cond` directly: instead it passes a function signaling the
> `fiber_cond` to tx via `tnt_tx_push` + `tnt_tx_flush`.

> It is important to wait for a change relative to the revision of *the
> snapshot* by which the request was built, rather than to reread the revision
> after getting the response: otherwise an update that came between sending the
> request and getting the response would be missed, and the waiting would hang
> until the next (possibly unrelated) change.

A revision bump does not mean that the needed ranges have changed: the revision
is common for the whole routing map. So after the wakeup the caller compares
the epoch of the range in the old and the new snapshot and, if it has not
changed, waits again with the remaining timeout. If there is no range with this
id in the new snapshot (a split or a merge), it is looked up again by the bounds
from the old snapshot.

```rust
// somewhere in TDB (`map` is a safe wrapper over the C API):
let mut view = map.view();
let parts = view.split(&lo, &hi)?;
// Execute the query on each part, collect ranges that turned out
// to be inactive on their shards into `missed` and locations the
// shards reported for them into `hints`.
...
// Each hint carries the epoch reported by the shard.
map.hint(&hints);
let deadline = Instant::now() + timeout;
let mut rx = map.watch();
while !missed.is_empty() {
    let revision = view.revision();
    let state = tokio::time::timeout_at(
        deadline,
        rx.wait_for(|s| s.revision > revision || s.is_dropped),
    )
    .await??;
    if state.is_dropped {
        return Err(Error::RoutingMapDropped);
    }
    let new_view = map.view();
    // For each range from `missed` take its bounds from `view`
    // (lower inclusive, upper exclusive) and resolve them in
    // `new_view` with split().
    // Retry the query on the parts whose location has changed,
    // leave the rest in `missed`. Pass the hints from the retried
    // requests with map.hint().
    ...
    view = new_view;
}
```

### Hints

Some time passes between the moment a shard stops considering a range active
and the moment the router learns its new location from the receiving shard. To
avoid waiting for this update, a hint is used: the shard that returned inactive
ranges reports their locations known to it (where the range was sent).

> An analogy with vshard: a storage returns `destination` in `WRONG_BUCKET` /
> `TRANSFER_IS_IN_PROGRESS`, and the router updates `route_map` at once and
> retries the request.

For that a shard knows where and with which epoch (see [range
epochs](#range-epochs)) its ranges were sent, at least for some time after a
move (an analogue of the `SENT` record in `_bucket` and of `M.route_map` on a
vshard storage, see "Ranges storage" in
[documents](13888-builtin-sharding.md#documents)), and a shard response with
inactive ranges (see [extension of shard
methods](sharded_spaces.md#extension-of-shard-methods)) contains their
locations and epochs if they are known.

The caller passes the hints to the routing map as is:

```C
/** A hint about a range location received from a shard. */
struct routing_map_hint {
    uint64_t range_id;
    /** Epoch the range was sent with, as reported by the shard. */
    uint64_t epoch;
    /** Replicaset uuid the range is located on, as reported by a shard. */
    const char *replicaset_uuid;
    uint32_t replicaset_uuid_len;
};

/**
 * Pass location hints to the map. Can be called from any thread.
 *
 * Hints are applied asynchronously in the routing map thread, the
 * function doesn't wait for it. A hint is applied only if the map
 * has a range with this id and its epoch is less than the hint's one,
 * otherwise it's ignored. Hints about
 * replicasets unknown to the router are ignored too. All the applied
 * hints of one call bump the revision once, so subscribers are notified
 * as usual (see routing_map_subscribe()).
 */
void
routing_map_hint(struct routing_map *map,
                 const struct routing_map_hint *hints, size_t hint_count);
```

Hints are applied asynchronously, so the caller gets no result: it waits for
the revision to grow through a subscription and checks the locations by a new
snapshot, as without hints. If the range has already moved further, a request
to the given replicaset returns it as inactive with a new hint (with a greater
epoch). The number of such retries is limited by the request timeout.

The core remains the only writer of the routing map: the caller does not change
it directly, but passes the information received from shards, and the core
applies it by the rules of [range epochs](#range-epochs).

### Range epochs

Each range has an epoch -- a number that is increased on each change of the
range (a move, a split, a merge). Unlike the revision of the routing map, the
epoch is a property of the range in the cluster, not of the router:

- The epoch is stored together with the range metadata (see "Ranges storage"
  in [documents](13888-builtin-sharding.md#documents)). A new epoch is assigned
  at the commit of a move, and the range is activated with it on the receiving
  shard. So a pair (range, epoch) determines the location unambiguously, and
  the sending shard knows the epoch with which it sent the range.
- The ranges that appeared on a split or a merge get new ids and an epoch
  greater than the epochs of the source ranges (on a merge -- greater than the
  maximum of them). The disappeared ranges are removed with an epoch increase
  too.
- Discovery records (`list_ranges`) and hints contain range epochs.

Ranges intersecting by keys (at different moments of time) are always related
by splits and merges: one of them is an ancestor of the other. Since the epoch
grows along this chain, for any key the record of the range with the greatest
epoch is the actual one, even if the records belong to different range_ids.
aeon resolves the conflict the same way: the router stores the intersecting
records and chooses the one with the greatest epoch on a lookup.

The routing map stores for each range the latest epoch known to it (the
`epoch` field of `struct routing_range`) and applies changes by the rules:

- A range record from discovery (`list_ranges`) is applied to the parts of its
  interval where the epoch in the routing map is less than the epoch of the
  record: on them it replaces (cuts or removes) the intersecting ranges and
  updates the epoch together with the location. The parts where the epoch in
  the routing map is greater or equal are not changed. So an outdated
  discovery response from the sending shard that came after a move does not
  bring back the old location, and a record of the receiving shard with the
  same epoch as an already applied hint changes nothing: the location is the
  same.
- An outdated record of a removed range does not bring it back: its interval
  is already covered by descendant ranges with greater epochs (or by a removal
  record with a greater epoch, see below). So the epochs of removed ranges
  (tombstones) do not need to be stored separately and garbage collected on
  the router.
- A hint contains only the range_id, so it is applied only if the routing map
  has a range with this id and its epoch is less than the epoch of the hint. A
  hint about a range that is not in the routing map (for example, already
  replaced by descendants) is ignored.

Until the router learns about all descendants, the routing map can keep a cut
part of an ancestor range with the old location. A request by it goes to the
old location and gets an error, as with any outdated location. The descendants
covering this part come through discovery sooner or later: each key belongs to
some existing range, its epoch is greater than the epochs of the ancestors, and
it is in the full listing of the discovery sources.

Any change of a range location increases its epoch, so after the wakeup it is
enough for the caller to compare the epoch of the range in the old and the new
snapshot. Cutting a range changes its bounds, but not its epoch and location.

### Discovery

The router learns about ranges and their changes from discovery sources by a
protocol taken from aeon: a source notifies about changes through a watcher,
and the router fetches the changed range records incrementally. This protocol
is public: it can be used not only by Tarantool routers, but also by external
clients that maintain the routing map themselves (for example,
go-vshard-router).

Which instances are discovery sources depends on the way the range metadata is
stored (see "Ranges storage" in
[documents](13888-builtin-sharding.md#documents)): the master of each
replicaset with the `storage` role if ranges are stored on replicasets, or any
instance of the cluster if ranges are stored on the chancellery. The protocol
does not depend on it.

> The protocol of vshard is not taken as is, to minimize the amount of
> information transferred during balancing: for ranges, balancing of the
> cluster will eventually happen much more often than on adding a new
> replicaset, for example, it can be caused by an excessive load on a range.

Each change of a range record (activation, a move, a removal on a split or a
merge, a range appearing after a split or a merge) gets a position `seq` in the
log of range changes of the source, by which the incremental listing is done.
It should not be confused with the [range epoch](#range-epochs), which is a
property of the range in the cluster and by which the router decides whether
to apply a record.

The source publishes a watcher key:

```lua
-- Broadcast by the discovery source on each range record change.
-- `seq` is the position of the latest change on this source.
box.watch('box.sharding.ranges', function(key, value)
    -- value = {seq = <unsigned>}
end)
```

And a listing function:

```lua
-- Returns range records changed after the given position in the order
-- of their change, at most `limit` records.
--
-- opts.pos   -- position to continue from (as returned by the previous
--               call), nil to list from scratch.
-- opts.limit -- max number of records to return.
--
-- Returns a table:
-- * ranges     -- array of range records (see below).
-- * pos        -- position to pass to the next call.
-- * is_last    -- false if there are more records after `pos`.
-- * is_restart -- true if the listing could not be continued from the
--                 given position (a tombstone after it was already
--                 garbage collected) and was restarted from scratch.
box.sharding.list_ranges(opts)
```

A listing position is a table `{seq = <unsigned>, restart_seq = <unsigned>}`
(`restart_seq` can be absent). A client passes it back as is and can read only
`pos.seq` to compare it with `seq` from a watcher notification. The fields of
a position:

- `seq` -- the position of the last returned record.
- `restart_seq` -- the greatest position in the log of the source at the start
  of a listing from scratch; it is removed from the position when the listing
  passes it.

A source decides whether a restart is needed the same way as aeon
(`schema_list_ranges` in `aeon/storage/schema.lua`). A source stores `gc_seq`
-- the greatest position among the tombstones it has deleted. The listing
continues from the passed position only if `gc_seq` is not greater than the
bound:

- `restart_seq`, if the listing from scratch has not passed it yet. A tombstone
  with a position not greater than `restart_seq` was already a tombstone when
  the listing started, so a client that started from scratch saw neither it nor
  the `active` record preceding it. A range that became a tombstone after the
  listing started gets a position greater than `restart_seq`, and its deletion
  causes a restart.
- `seq` in other cases: a deleted tombstone with a position greater than `seq`
  has not been read by the client, and it can cancel a record the client has
  already read.

Otherwise the source starts the listing from scratch, returns
`is_restart = true` and a new position, which can be less than the passed one.

Without `restart_seq` a listing from scratch on a source where tombstones are
collected could restart forever: any deletion after the start of the listing
would be after the current position. But even with it the listing can restart
again and again if tombstones are deleted faster than the client reaches them.
For example, a listing started with `restart_seq = 100`, the client read the
record of range R with the position `35`, then R moved away (its record became
a tombstone with the position `101`), and the tombstone was deleted before the
client reached `101`: the next listing restarts with a new `restart_seq`, and
it can repeat on every attempt. So a source keeps tombstones for at least a
given time (see the guarantees below).

The format of a range record:

- `id` -- range_id.
- `range_group` -- the id of the colocation group.
- `lo`, `hi` -- the range bounds (MsgPack arrays, `nil` means infinity).
- `epoch` -- the [range epoch](#range-epochs).
- `status`:
  - `active` -- the range is located on the replicaset `location` with the
    epoch `epoch`. A range whose move has started but not finished stays
    `active` on the sender: a move is an internal state of the shard, and
    requests over such a range get an error with a hint.
  - `removed` -- the range is removed (on a split or a merge). New ranges with
    their own `active` records appear instead of it.
- `location` -- the uuid of the replicaset storing the range, for `active`
  (a string).

A source keeps `removed` records (and records that the ranges storage considers
tombstones, for example, the sender's record about a range that moved away) for
at least `sharding.tombstone_retention` seconds (3600 by default, like
`zombie_linger_timeout` in aeon) from the moment the record became visible to
clients, and then deletes them (the rest of the deletion policy is an
implementation detail). Deleting a tombstone that a client has not read yet
leads to `is_restart` on the next listing.

The guarantees of a source:

- A record that a client has seen at some position (through `list_ranges`) is
  not replaced by another record at the same position, including after a
  master change of the source, and hints in shard responses are built only
  from such records. For example, a record becomes visible only when a master
  change cannot lose it, or, if it can, the new master gets it again with the
  same content (see "Ranges storage" in
  [documents](13888-builtin-sharding.md#documents)).
- A listing position received from a source stays valid after a master change
  of the source: listing from it does not skip changes (in particular,
  `gc_seq` is not lost on a master change).
- A range epoch is not reused: two records with the same range_id and epoch
  have the same location.
- A tombstone is kept for at least `sharding.tombstone_retention` from the
  moment it became visible to clients. So a listing from scratch that a client
  passes faster than this time finishes without restarts: tombstones deleted
  before its start have positions not greater than `restart_seq`, and
  tombstones that appeared during the listing still exist when the client
  reaches them. Continuing a listing from a saved position restarts at most
  once, after which the listing from scratch finishes.

Without the first three guarantees the protocol is incorrect:

- A router has read the changes up to `seq = 100` from the old master, and the
  new master has got them only up to `95`. If other changes on the new master
  get the positions `96..100`, the router continuing the listing from the
  position `100` skips them.
- A router has read a record about a move to X with the epoch `E`, which has
  not reached the replicas. The new master sends the range to Y with the same
  epoch `E`, and the router discards this record by the epoch rule: the
  location stays X forever.

How the guarantees are provided, including in asynchronous replicasets, is
described in "Ranges storage" in
[documents](13888-builtin-sharding.md#documents).

### Router protocol

For each discovery source (for example, for each replicaset of the cluster
configuration with the `storage` role, see [replicasets storing
shards](sharded_spaces.md#replicasets-storing-shards), if ranges are stored on
replicasets) the routing map thread:

1. Subscribes to `box.sharding.ranges` on the source.
2. On a notification, if `value.seq` is greater than `seq` of the saved
   position, calls `list_ranges` page by page starting from the saved position
   until it gets `is_last`.
3. Applies each record by the rules of [epochs](#range-epochs): a record is
   applied to the parts of its interval where the epoch in the routing map is
   less than the epoch of the record.
   - `active` -- the location of the range is `location`.
   - `removed` -- the interval of the range stays in the routing map with an
     unknown location and the epoch of the record until it is replaced by the
     descendant ranges (their epochs are greater). The descendants appear
     together with the removal, so they usually come in the same listing.

   All records of one page are applied together and increase the
   [revision](#revisions) of the routing map once.
4. Saves the position `pos` from the response.

The router does not handle `is_restart` specially: it saves the returned
position, as after any page, and continues the listing from it. The records of
a listing from scratch are applied by the same epoch rules:

- Records the router has already applied change nothing (their epoch is not
  greater than the known one), so a repeated listing is idempotent and does
  not increase the revision.
- The router loses only the tombstones deleted by the source before the router
  read them. Each such tombstone is covered by an existing record with a
  greater epoch, which is in the full listing of some source (see [range
  epochs](#range-epochs)). If range R was split on shard A into R1 and R2, and
  the `removed` record of R is deleted, the listing of A from scratch contains
  R1 and R2, which replace R. If R moved from A to B, and the record of A about
  it is deleted, the router keeps the location A until it reads the record of
  B, which B published on activating R. A request to A gets an error meanwhile,
  as with any outdated location.

`is_restart` is needed by clients that store records separately for each source
(like aeon or go-vshard-router) and reset them on a restart, as well as for
logs and metrics.

Listing positions and the routing map are stored only in the memory of the
routing map thread. After a restart the router makes a full listing of all
sources. Until it is finished, the location of some ranges can be unknown (see
`replicaset_uuid == NULL` in `struct routing_range`).

On reconnecting to a source (including after a master change) the router
continues the listing from the saved position: by the guarantees of the source
it stays valid.

Differences from aeon:

- In aeon the epoch of a record is a position in the log of the shard, and on
  a conflict of records of different shards the router chooses the record with
  the greatest epoch. Here the position (`seq`) and the range epoch are
  separated, so records of different shards are compared by the range epoch,
  which is comparable between shards.
- In aeon the router keeps the cache of ranges in a space, records are bound
  to the shard they were received from and can intersect: a conflict is
  resolved on a lookup by choosing the record with the greatest epoch, and on
  `is_restart` the cache of the shard is reset. Here the routing map is stored
  only in memory and has no intersections: a conflict is resolved when a record
  is applied (the greatest epoch wins), and `is_restart` is not handled
  specially.
- Records contain `location`, so the sender's record about a range that moved
  away gives the new location by itself, even if the router has not read the
  records of the receiving shard yet.
- A notification contains `seq`, so that the router can skip the listing if it
  has already read all changes.
- In aeon the position `{epoch, restart_epoch}` uses the epoch of a record;
  here `{seq, restart_seq}` uses the position in the log of the source.

### Lua

The routing map is available on a router from Lua (for example, to implement
the methods remaining in crud) through a read-only view space of the colocation
group:

```lua
-- The range group `customers` is keyed by customer_id (unsigned).
tarantool> router.range_group.customers.routing_map:fselect()
---
- |-
  +-----+------+------+--------------------------------------+
  | id  |  lo  |  hi  |           replicaset_uuid            |
  +-----+------+------+--------------------------------------+
  |  1  | null |[1000]|"c0f6b1a2-7d3e-4f5a-9b8c-1d2e3f4a5b6c"|
  |  2  |[1000]|[1500]|"5e8d2c41-3a9f-4b7e-8c6d-0f1e2d3c4b5a"|
  |  3  |[1500]|[2000]|                 null                 |
  |  4  |[2000]| null |"c0f6b1a2-7d3e-4f5a-9b8c-1d2e3f4a5b6c"|
  +-----+------+------+--------------------------------------+
...

tarantool> router.range_group.customers.routing_map:get{2}
---
- [2, [1000], [1500], '5e8d2c41-3a9f-4b7e-8c6d-0f1e2d3c4b5a']
...

tarantool> router.range_group.customers.routing_map:revision()
---
- 17
...
```

The format of the tuples of the view space:

- `id` -- range_id, the primary key of the view space.
- `lo` -- the lower bound of the range (a full sharding key), `null` means
  -inf.
- `hi` -- the upper bound of the range, `null` means +inf.
- `replicaset_uuid` -- the uuid of the replicaset storing the range, `null` if
  the location is unknown.

The tuples are sorted by range_id, not by bounds: when splits and merges
appear, the ids of new ranges will not have to follow the key order. In the
example the location of range 3 is not known to the router yet (for example,
right after a restart of the router, before discovery is finished).

Each `select` / `fselect` / `get` call reads one snapshot of the routing map.
Two consecutive calls can see different revisions.
