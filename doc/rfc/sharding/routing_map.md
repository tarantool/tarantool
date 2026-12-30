# Routing map

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

The routing map is the mapping of the ranges of a colocation group to
replicasets maintained by routers and the chancellor. A thread-safe C API is
introduced to read the routing map from other threads (for example, from the
Rust code of TDB): locating the ranges of a scan, a key or a batch of keys,
waiting for updates, hints about range locations, range epochs. The document
describes revisions, discovery, the protocol of updating the routing map between
shards and a router, the Lua API and the implementation.

## Overview

Each colocation group (`range_group`, see [range_group.md](range_group.md)) has
its own routing map on a router. It stores for each range:

- range_id -- the numeric identifier of the range;
- the bounds `[lo, hi)`, each of which can be infinite;
- the replicaset storing the range according to the latest data known to the
  router.

The intervals whose location is not known to the router (for example, until the
initial discovery is finished) are stored as gaps: a gap has bounds, but no
range_id. The ranges and the gaps together always cover the whole key space
without intersections.

The routing map is updated by the core: shards notify the router about changes
of their ranges (a move, a split, a merge).

The SQL engine of TDB needs read access to the routing map from Rust code. It
is proposed to add a thread-safe C API for that.

A thread calling the functions of this RFC marked as callable from any thread
(most of the routing map API, the encoding and decoding of range filters and
hints) must be a cord: the functions report errors via diag and may allocate
results on the region, which belong to a cord. For external threads (for
example, the threads of the TDB runtime) the module API gets functions
initializing the calling thread as a cord and releasing it (the working names
are `tnt_cord_init()` and `tnt_cord_destroy()`).

The caller only reads the routing map and can pass location hints received from
shards (see [hints](#hints)).

Routing maps are updated only in tx: updates come from shards over the network
(notifications about range changes, discovery, hints). Everything needed for
that is already in tx: the cluster configuration (the list of replicasets and
their URIs), DDL (creating and dropping colocation groups) and connections to
the shards. Updates are rare compared to reads, and reads from other threads do
not involve tx (see [implementation](#implementation)).

The routing map is an opaque structure:

```C
struct routing_map;
```

### Revisions

The routing map has a monotonically growing revision. It is increased on each
change visible through the API: a change of a range location or epoch, a range
appearing or disappearing (a split, a merge). The epoch can change without the
location: for example, a range has moved to another replicaset and back between
two updates, and the requests waiting for it must be woken up. Several changes
applied at once increase the revision once.

The revision answers only the question "has the routing map changed" and is
used for:

- Waiting for updates: a lookup returns its revision, and subscribers get the
  new one (see [waiting for an update](#waiting-for-an-update)), so the
  condition "the routing map has changed after this lookup" is checked
  without requirements on the order of the caller's actions.
- A cheap check whether cached routing decisions are up to date (for example,
  the located ranges of a scan for a prepared statement): it is enough to
  compare the revision with the current one via `routing_map_revision()`.
- Observability and debugging.

The revision is local to the routing map on the given router: its values cannot
be compared between routers or between different routing maps, and it does not
order events in the cluster. Range epochs are responsible for that (see [range
epochs](#range-epochs)): they decide whether to apply a range update, and the
caller uses them to find out whether a specific range has changed.

### Getting a routing map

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
```

A pointer to `struct routing_map` is stored in other threads (for example, in
TDB), so the routing map is freed not when the group is dropped, but when the
last reference is released (`routing_map_unref`). After the group is dropped,
the routing map is marked dropped, and until it is freed:

- lookups work as if the routing map consists of a single gap;
- `routing_map_subscribe` succeeds, and the callback is called in tx with
  `is_dropped = true` soon after it;
- `routing_map_hint` ignores hints.

Group ids are not reused (see [lifetime of a
group](range_group.md#lifetime-of-a-group)), so `routing_map_by_group` with the
id of a dropped group never returns the routing map of another group. Space ids
are reused: if a space is dropped and a new space gets its id,
`routing_map_by_space` returns the routing map of the group of the new space.

### Ranges and keys

```C
/** Location of a range. */
struct routing_range {
    uint64_t id;
    /** Lower bound (MsgPack array), NULL means -inf. */
    const char *lo;
    const char *lo_end;
    /** Upper bound (MsgPack array), NULL means +inf. */
    const char *hi;
    const char *hi_end;
    /** Uuid of the replicaset storing the range. */
    const char *replicaset_uuid;
    uint32_t replicaset_uuid_len;
    /** Range epoch known to the router, see "Range epochs". */
    uint64_t epoch;
};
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
`routing_map_locate` when a request is retried.

Requirements on the completeness of keys:

- The range bounds in the routing map are always full sharding keys (or
  infinity).
- The interval bounds of `routing_map_locate` can be partial keys (prefixes
  of the sharding key).

An infinite bound is represented by `NULL`, not by an empty array: in the
arguments of `routing_map_locate` an empty array would be indistinguishable
from a partial key of zero length.

Keys are compared with the key_def of the sharding key of the group (see [the
group API](range_group.md#api)). The keys of all spaces of a group have the
same parts, so the routing map of a group can compare the keys of any of its
spaces.

### Locating a scan

Step (3) of [extension of shard
methods](sharded_spaces.md#extension-of-shard-methods) needs the list of
replicasets and the keys to be read from each for a scan. A scan is set by one
or several intervals of keys, and the keys can be partial.

An interval is set by two bounds, each marked as included in the interval or
not.

> A half-open interval `[lo, hi)` is not enough, because for a predicate on a
> prefix of a composite sharding key the upper bound must be the key following
> all keys with this prefix, and such a key cannot be built for strings.

```C
/** A bound of a key interval. */
struct key_bound {
    /** MsgPack array, possibly a partial key. NULL means infinity. */
    const char *key;
    const char *key_end;
    /** Whether keys equal to `key` belong to the interval. */
    bool is_inclusive;
};

/** An interval of keys. */
struct key_interval {
    struct key_bound lo;
    struct key_bound hi;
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
customer_id = 42`), both bounds are this key, and the result contains at most
one range. Requests by a key (for example, a write of a single row) are routed
the same way.

The intervals of a scan are passed as a [range
filter](sharded_spaces.md#range-filters).

```C
/** A replicaset and the part of a scan located on it. */
struct routing_map_part {
    const char *replicaset_uuid;
    uint32_t replicaset_uuid_len;
    /**
     * Keys to be read from the replicaset. The intervals are sorted and
     * don't intersect, the adjacent ones are joined.
     */
    struct range_filter filter;
    /** Ranges intersecting the filter, sorted by `lo`. */
    const struct routing_range *ranges;
    size_t range_count;
};

/**
 * The ranges of a scan grouped by replicasets. They are immutable, and all
 * pointers got from them are valid until they are deleted, even if the map is
 * updated or dropped in the meantime.
 */
struct routing_map_routes;

/**
 * Find the ranges intersecting at least one interval of the filter and
 * group them by replicasets. The keys of the filter are copied.
 *
 * Returns NULL and sets diag on an error, including a malformed bound.
 * Can be called from any thread.
 */
struct routing_map_routes *
routing_map_locate(struct routing_map *map,
                   const struct range_filter *filter);

/** Can be called from any thread. */
void
routing_map_routes_delete(struct routing_map_routes *routes);

/** Revision of the map the ranges were located on. */
uint64_t
routing_map_routes_revision(const struct routing_map_routes *routes);

/** Parts of the scan, one per replicaset. */
const struct routing_map_part *
routing_map_routes_parts(const struct routing_map_routes *routes,
                         size_t *part_count);

/**
 * The part of the scan falling into gaps. It can be passed to
 * routing_map_locate() as is.
 */
const struct range_filter *
routing_map_routes_unknown(const struct routing_map_routes *routes);
```

The filter of a part is the intersection of the filter of the scan with the
ranges located on the replicaset. The caller sends it to the shard, which passes
it to the read methods.

> Example: the ranges are R1 `[0, 100)` and R2 `[100, 200)` on replicaset A and
> R3 `[200, 300)` on replicaset B. For the predicate `25 < a AND a < 225` the
> filter of A is the single interval `25 < a AND a < 200`, and the filter of B
> is `200 <= a AND a < 225`.

The filter does not replace the predicates of the query: for example, for a
colocated join it is built from the predicates of all its scans.

`ranges` are needed to retry requests (see [waiting for an
update](#waiting-for-an-update)) and are not sent to the shard.

All intervals are processed on one revision of the routing map. Separate calls
for each interval could see different revisions: for example, a range could be
in one result and the ranges it was split into in another one, and merging such
results could read some keys twice. So all intervals that must be consistent
with each other are passed in one call:

- the intervals of one predicate, for example, `region IN ('eu', 'us')`;
- the scans of a colocated join with different predicates on the joined spaces;
- the ranges to be retried (see [waiting for an
  update](#waiting-for-an-update)).

The same function routes a batch of rows (for example, for `box_insert_arrow`).
The caller passes a filter with the sharding keys of the rows as single-key
intervals, and gets for each replicaset the filter with its keys. If the rows
are sorted by the sharding key, the caller distributes them in one pass, since
the keys in the filters are sorted too. All the keys are looked up on one
revision. The keys falling into gaps are returned by
`routing_map_routes_unknown`.

### Waiting for an update

The scenario: the engine located a scan, sent requests to the shards, and some
shards returned ranges that are not active on them (see
`box_range_filter_check`). There are two cases, and the shard reports which one
it is:

- The range has moved away or disappeared after a split or a merge: the location
  in the routing map is wrong. The engine needs to wait until the router learns
  the new location and to retry the request there.
- The range is [not ready](#ranges-that-are-not-ready): the location can be
  right, so the routing map may never change. The engine needs to retry the
  request after a short delay.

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
 * The callback is called in tx. It must be cheap and must not block,
 * yield, raise errors or call the routing map API (in particular,
 * routing_map_unsubscribe()): it delays the whole tx thread.
 *
 * Several revision bumps may be coalesced into a single call. When the
 * callback is called with `revision`, lookups already see at least that
 * revision.
 *
 * If the map is already dropped, the callback is scheduled to tx and
 * called once with `is_dropped` = true.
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
  called. Otherwise a woken request could read the old version and fall asleep
  again.
- Unsubscribing from another thread. `routing_map_unsubscribe` is synchronized
  with the callback calls (for example, by a mutex on the list of subscribers),
  so `ctx` can be freed after it returns. The callback cannot unsubscribe
  itself: it would lead to a deadlock.
- Dropping the routing map (dropping the colocation group). The callback is
  called the last time with `is_dropped = true`, so that waiting requests fail
  instead of hanging until the timeout.
- Granularity. A subscription is made to the whole routing map, not to single
  ranges: range ids change on splits and merges, and the needed ranges are
  checked by a new `routing_map_locate` after the wakeup anyway (see below).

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
    let sender = unsafe { &*(ctx as *const watch::Sender<RevisionState>) };
    // Doesn't block: just stores the value and wakes the receivers.
    sender.send_replace(RevisionState { revision, is_dropped });
}
```

> The subscription must be made before reading the initial revision: first
> `routing_map_subscribe`, then `watch` is initialized with
> `routing_map_revision()`. In the reverse order an update between reading the
> revision and subscribing would be lost. After that no notifications are lost:
> `watch` keeps the latest value, so it does not matter whether an update came
> before or after the request started waiting.

> If waiting from a tx fiber is needed, no separate API is required: a separate
> subscription is enough. The callback is called in tx, so it can signal a
> `fiber_cond` directly.

> It is important to wait for a change relative to the revision of *the routes*
> by which the request was built, rather than to reread the revision after
> getting the response: otherwise an update that came between sending the
> request and getting the response would be missed, and the waiting would hang
> until the next (possibly unrelated) change.

A revision bump does not mean that the needed ranges have changed: the revision
is common for the whole routing map. So after the wakeup the caller locates the
intervals of the missed ranges again. The missed ranges are looked up by
intervals, not by ids: after a split or a merge the new ranges have other ids.

A range that already missed with the same epoch is retried only if it was not
ready, and only after its delay. The delay grows with each attempt, for example,
from 10 ms to 1 s. So the caller waits for a revision change or for the nearest
delay to expire, whichever comes first, within the timeout of the request.

```rust
// somewhere in TDB (`map` is a safe wrapper over the C API):
let mut routes = map.locate(&filter)?;
// Intervals that are still to be read, own copies of the keys.
let mut missed = routes.unknown();
// (range id, epoch) of the ranges that turned out to be inactive -> when
// to retry: Some(instant) if the range was not ready, None if its location
// is wrong.
let mut tried: HashMap<(u64, u64), Option<Instant>> = HashMap::new();
// Execute the query on each part, passing its filter. Add the intervals
// the shards returned as unavailable to `missed` as is, and the ranges of
// the part intersecting them to `tried`. Collect locations the shards
// reported into `hints`.
...
// Each hint carries the epoch reported by the shard. The wrapper sends
// the hints to tx, where routing_map_hint() is called, and doesn't wait.
map.hint(hints);
let deadline = Instant::now() + timeout;
let mut rx = map.watch();
while !missed.is_empty() {
    let revision = routes.revision();
    // The nearest retry of a range that was not ready.
    let retry_at = tried.values().flatten().min().copied();
    let wakeup = retry_at.map_or(deadline, |t| t.min(deadline));
    let changed = tokio::time::timeout_at(
        wakeup,
        rx.wait_for(|s| s.revision > revision || s.is_dropped),
    )
    .await;
    match changed {
        Ok(state) if state?.is_dropped => {
            return Err(Error::RoutingMapDropped);
        }
        Err(_) if Instant::now() >= deadline => {
            return Err(Error::Timeout);
        }
        // The map has changed or it's time to retry.
        _ => {}
    }
    routes = map.locate(&missed)?;
    // Remove from `tried` the ranges whose retry time has come and the
    // ones that are not in `routes` with the same epoch anymore. Retry the
    // query on the parts, excluding the ranges which are in `tried` from
    // their filters. Build new `missed` from routes.unknown(), the excluded
    // intervals and the ones that turned out to be unavailable again. Pass
    // the hints from the retried requests with map.hint().
    ...
}
```

#### Ranges that are not ready

A range is not ready if it is inactive for the request, but the shard has no
[committed record](#discovery) that the range has moved away or has been
removed:

- The range is being received. A router can learn the new location before the
  receiver activates the range: from a hint or from the record of the sender.
- The range is being sent, and the move can still be cancelled (for writes and
  requests needing RW references). If it is cancelled, the range becomes
  available again on the same shard with the same epoch.
- The range is locked before a split or a merge.
- The range is unknown to the shard: for example, a replica lags and has not
  applied the records about the range yet.

In all these cases the request can succeed on the same shard later without any
change of the routing map. So the shard reports their keys explicitly (see [keys
that are not ready in a shard
response](sharded_spaces.md#keys-that-are-not-ready-in-a-shard-response)), and
the caller retries them after a delay. If a replica is not ready, the caller can
also retry the request on another instance of the replicaset at once.

A lagging replica can also have an old record that the range was sent away,
while the range has already returned to its replicaset. Then the replica returns
an outdated hint. The caller detects it by the epoch: if the epoch of the hint
is less than the epoch of the range in the routing map by which the request was
sent, the range is considered not ready.

> Example: a range was sent from A to B with the epoch 5 and returned to A with
> the epoch 6. A replica of A has applied only the first move and returns the
> hint "B, epoch 5" for a request sent by the epoch 6. The routing map ignores
> the hint, and the caller retries the request after a delay.

If the range was sent long ago and its record has been deleted, it is unknown to
the shard and considered not ready too. The caller retries it in vain until the
router learns the new location through discovery.

#### Merge of a processed range

While a request waits for the location of a missed range, the range can be
[merged](sharded_spaces.md#range-splits-and-merges) with a range the request has
already processed. A retry over the whole merged range would process the keys of
the second range twice. It does not happen, since a retry contains only the
intervals returned as unavailable, and the shard checks that it stores the keys,
not that the ranges are the same.

> Example: a scan covers R1 `[0, 50)` and R2 `[50, 100)`. R2 has been read, and
> R1 turned out to be inactive, since it had moved to the shard of R2. Then R1
> and R2 are merged into R3 `[0, 100)`. The retry is executed with the filter
> `[0, 50)`, so the keys of R2 are not read again.

A user function called on shards (for example, by `map_callrw`) gets the filter
too and must process only its keys (see [calling a function under a range
reference](range_ref.md#calling-a-function-under-a-range-reference)).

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

**A shard returns a hint only when the move can no longer be cancelled.**
Otherwise the routing map would get a location with an epoch that never came
into effect, and by the rules of [range epochs](#range-epochs) the record of the
sender with the old epoch would not bring the right location back. Until that
moment the range is [not ready](#ranges-that-are-not-ready) on the sender.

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
 * Apply location hints to the map. Can be called only from tx. Doesn't
 * yield, the hints aren't used after return.
 *
 * A hint is applied only if the map has a range with this id and its
 * epoch is less than the hint's one, otherwise it's ignored. Hints about
 * replicasets unknown to the router are ignored too. All the applied
 * hints of one call bump the revision once, and subscribers are notified
 * before return (see routing_map_subscribe()).
 */
void
routing_map_hint(struct routing_map *map,
                 const struct routing_map_hint *hints, size_t hint_count);
```

The routing map is modified only in tx, so another thread passes hints to tx
itself, for example, via `tnt_tx_push()` and `tnt_tx_flush()`. The hints and the
data they point to must stay valid until the call in tx, and the reference to
the routing map must be held until then too. This way the caller controls how
the hints are passed: for example, it can batch the hints of several requests.

The caller does not need to wait for the call in tx: it waits for the revision
to grow through a subscription and checks the locations by a new
`routing_map_locate`, as without hints. If the range has already moved further,
a request to the given replicaset returns it as inactive with a new hint (with a
greater epoch). The number of such retries is limited by the request timeout.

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

The routing map stores the latest known epoch for each range (the `epoch` field
of `struct routing_range`) and for each gap. Initially the routing map consists
of a single gap with the epoch 0. Changes are applied by the rules:

- An `active` record from discovery (`list_ranges`) is applied if its epoch is
  greater than the epochs of all ranges and gaps on its interval: the range
  replaces them.
- If a part of the interval has an epoch that is greater than or equal to the
  epoch of the record, the record is outdated or already applied. The parts with
  a greater or equal epoch are not changed. The other parts, if any, become
  gaps with the epoch of the record: a range with a greater epoch on a part of
  the interval means that the range of the record has been split or merged.
- A `removed` record turns the parts of its interval with a less epoch into gaps
  with the epoch of the record.
- A range intersecting the changed parts is removed as a whole, even if it goes
  beyond them: the new record belongs to its descendant, so the range no longer
  exists. The rest of its interval becomes a gap with its epoch.
- A hint contains only the range_id, so it is applied only if the routing map
  has a range with this id and its epoch is less than the epoch of the hint. A
  hint about a range that is not in the routing map (for example, already
  replaced by descendants) is ignored.

So an outdated discovery response from the sending shard that came after a move
does not bring back the old location, and an outdated record of a removed range
does not bring the range back: its interval is already covered by ranges or gaps
with greater or equal epochs. The epochs of removed ranges (tombstones) do not
need to be stored separately and garbage collected on the router.

> Example: range R `[0, 100)` is located on shard A. It is split into
> `[0, 50)` and `[50, 100)`, the first one is split into `[0, 25)` and
> `[25, 50)`, and the range R4 `[25, 50)` moves to shard B. The router can read
> the record of R4 from B before the records of A about the splits. Then R is
> replaced by the gap `[0, 25)`, the range R4 and the gap `[50, 100)`. Keeping
> the parts of R with the location A would be useless: A does not have R
> anymore and would reject requests over it.

The gaps are filled through discovery sooner or later: each key belongs to some
existing range, its epoch is greater than the epochs of the ancestors, and it is
in the full listing of the discovery sources.

Any change of a range location increases its epoch. So if a range has missed
because of a wrong location, it is enough for the caller to compare its epoch
with the epoch it was tried with. It does not apply to ranges that are [not
ready](#ranges-that-are-not-ready): they can become available with the same
epoch. The bounds of a range never change: a split and a merge create
ranges with new ids.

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
-- opts.limit -- max number of records to return. If it is not set or
--               exceeds the maximum of the source, the maximum is used.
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

The source limits the page size, since the function is public and a large page
would block tx of the source. The maximum will be chosen by a benchmark at the
implementation stage. A client must not rely on getting `limit` records: the end
of the listing is determined only by `is_last`.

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
  - `active` -- the range is located on the replicaset `location` with the epoch
    `epoch`. A range whose move has started but not finished stays `active` on
    the sender until the move can no longer be cancelled: a move is an internal
    state of the shard. Requests that cannot be executed over such a range get
    it as [not ready](#ranges-that-are-not-ready), without a hint. Once the move
    cannot be cancelled, the record stays `active`, but gets the new `location`
    and the new epoch, so the router learns the new location from either side of
    the move.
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
replicasets) the router does the following in tx:

1. Subscribes to `box.sharding.ranges` on the source.
2. On a notification, if `value.seq` is greater than `seq` of the saved
   position, calls `list_ranges` page by page starting from the saved position
   until it gets `is_last`.
3. Applies each record by the rules of [epochs](#range-epochs):
   - `active` -- the location of the range is `location`.
   - `removed` -- the interval of the range becomes a gap until it is filled by
     the descendant ranges (their epochs are greater). The descendants appear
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

Listing positions and the routing map are stored only in memory. After a restart
the router makes a full listing of all sources. Until it is finished, the
routing map can have gaps.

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
- `replicaset_uuid` -- the uuid of the replicaset storing the range.

The tuples are sorted by range_id, not by bounds: when splits and merges
appear, the ids of new ranges will not have to follow the key order. Gaps are
not returned, since they have no range_id. In the example the interval
`[1500, 2000)` is a gap: its location is not known to the router yet (for
example, right after a restart of the router, before discovery is finished).

Each `select` / `fselect` / `get` call reads one revision of the routing map.
Two consecutive calls can see different revisions.

## Implementation

### Storage

A routing map consists of immutable records of ranges and gaps and two B+trees
(`bps_tree`) storing pointers to them, the same structure as in memtx tree
indexes:

- by `lo` (ranges and gaps) -- for lookups by a key and locating a scan. The
  records cover the whole key space without intersections, so the record of a
  key is the one with the greatest `lo` not exceeding the key;
- by `id` (only ranges) -- for lookups by an id (Lua) and applying hints.

If the set of ranges was constant, a sorted array would be enough: only the
locations would change. But [splits and
merges](sharded_spaces.md#range-splits-and-merges) add and remove ranges in the
middle of the key order, which takes O(R) in an array, where R is the number of
ranges, and O(log R) in a tree.

A range record holds everything returned in `struct routing_range`: the id, the
bounds, the uuid and the epoch. A gap record holds the bounds and the epoch. A
record is never modified: to change a range, tx allocates a new record and
replaces the pointer to it in both trees.

The routing map has its own copy of the key_def of the sharding key, so lookups
from other threads do not access the schema.

### Versions

Tree blocks are allocated by matras, which supports read views with
copy-on-write. Creating a read view takes O(1), and it can be read from any
thread without locks while tx modifies the tree.

Tree nodes (blocks of 512 bytes) refer to each other by block ids, and matras
translates an id to an address via two levels of pointer tables. The unit of
allocation and copying is an extent: a pointer table or several blocks with
adjacent ids. When a block is modified for the first time after creating a read
view, matras copies the extent with the block and the two tables on the way to
it. The block id does not change, so the parent nodes are not copied.

So a change of a range location usually copies 3 extents in each tree,
regardless of the number of ranges. More are copied if several nodes are
modified: on a split or a merge of nodes, or if the range is the last one in its
leaf (an inner node stores a copy of the pointer to it).

With memtx extents (16 KB) it would be 96 KB per change, so the routing map uses
its own matras allocator with extents of 2 KB: 12 KB per change. Such a tree has
at most 256 * 256 * 4 = 262144 blocks, which is about 8 million ranges with
half-full leaves (a leaf holds up to 62 pointers).

### Views

Lookups are done through an immutable view of the routing map, which is an
internal structure and is not available in the API:

```C
struct routing_map_view;
```

A view contains the read views of both trees, the revision and a reference
counter. Matras read views can be created and destroyed only in the thread
modifying the tree, so a view is created by tx, one per revision, and is shared
by all readers. The routing map stores a pointer to the latest view (the
published one) and holds a reference to it.

`struct routing_map_routes` holds a reference to the view until it is deleted,
so the bounds and the uuids are not copied even for a scan over all ranges.

Tx applies an update (a page of `list_ranges`, the hints of one call) as
follows:

1. Modifies the trees without yields. If nothing visible through the API has
   changed, stops here: for example, only the epoch of a gap has changed. Such
   changes get into the next published view.
2. Creates a new view with the next revision.
3. Replaces the pointer to the published view.
4. Calls the callbacks of the subscribers.
5. Releases its reference to the previous view.

To acquire a view, a reader reads the pointer and increments the counter of the
view. Between these two actions tx could replace the view and destroy it, so
they are done under a mutex of the routing map, which tx also takes in step 3.
The mutex is held only for these few instructions.

To release a view, a reader decrements the counter atomically. The thread that
released the last reference sends the view to tx for destruction
(`tnt_tx_push()` and `tnt_tx_flush()`), and if it is tx itself, destroys the
view at once. It happens at most once per revision, so frequent lookups do not
load tx.

The routing map is destroyed in tx too: after the last `routing_map_unref` tx
releases the published view, and the map is freed when all its views are
destroyed. When the group is dropped, tx publishes a view with a single gap.

### Applying listings

A listing can be large: after a restart the router reads the records of all
ranges from all sources. So it is applied page by page: tx applies one page of
`list_ranges` without yields, publishes one view for it, saves the listing
position and yields before applying the next page. The page size (`opts.limit`)
limits the time tx is blocked for. The router uses a constant, which will be
chosen by a benchmark at the implementation stage.

Between the pages:

- Readers see a partially applied listing: the ranges that have not been read
  yet are gaps or have outdated locations. It is handled as any outdated routing
  map.
- Pages of other sources and hints can be applied. By the rules of [range
  epochs](#range-epochs) the result does not depend on the order of the records.
  A hint can be ignored if the record of its range has not been applied yet, but
  the new location will come through discovery anyway.

### Freeing records

Matras versions only the tree blocks, but not the records they point to. A
record removed from the trees can still be visible in the existing views, so tx
puts it on the list of the latest view that sees it, that is, the published one
at the moment of the change.

When a view is destroyed, its list is passed to the previous existing view,
which can see these records too. If there is no older view, the records are
freed.

> A view held for a long time keeps the extents copied and the records removed
> since its creation. So `struct routing_map_routes` is expected to be kept for
> the time of a request, not stored permanently.
