# Range references

> The document is a part of the [builtin sharding
> RFC](13888-builtin-sharding.md).

## TL;DR

Range references protect the handling of a request on a shard from a range move
between transactions and yields and allow implementing a consistent map-reduce
over sharded spaces. The terminology and semantics are taken from the bucket
references and locks of vshard. The document describes range references inside
the handling of a request (a C API called from tx), references on replicas,
references bound to an IPROTO session, calling a function under a range
reference (`box.sharding.call`, an analogue of `vshard.storage.call`) and
monitoring of references.

## Lock API for ranges

The check that a range is active in write methods (see [extension of shard
methods](sharded_spaces.md#extension-of-shard-methods)) protects only one
operation. If the handling of a request on a shard consists of several
transactions or yields, the range can move away between them.

The requirement to the lock API: in the core and in TDB it must be possible to
implement a consistent map-reduce over sharded spaces -- each range is
processed exactly once, even if balancing runs in parallel and processing a
range on a shard takes several transactions, yields or requests. This RFC does
not fix a specific map-reduce algorithm (for example, in one stage with an
explicit `range_set` in each request or in two stages ref -> map, like
`vshard.router.map_callrw`). It needs:

- references on a set of ranges taken inside the handling of one request (a C
  API);
- references bound to an IPROTO session, which are held between several
  requests of one connection.

The terminology and semantics of references are taken from vshard: it is used
in production, and its protocol of moves and refs is proven in practice. The
differences are listed explicitly.

### References and locks in vshard

- `bucket_refro` / `bucket_unrefro` -- an RO reference. It is taken by read
  requests. While there are RO references, the rows of a bucket are not deleted
  from the shard (GC waits until the number of RO references becomes zero), but
  a move can start and finish.
- `bucket_refrw` / `bucket_unrefrw` -- an RW reference. It is taken by write
  requests. While there are RW references, a move of the bucket cannot start.
- `rw_lock` -- set when a bucket becomes `READONLY` before sending. New RW
  references are not taken after that (`BUCKET_IS_LOCKED`), and the move waits
  until the number of RW references becomes zero
  (`bucket_rw_lock_is_ready_cond`), with a timeout.
- `ro_lock` -- set when a bucket becomes `SENT` / `GARBAGE`. New RO references
  are not taken after that, and GC waits until the number of RO references
  becomes zero.
- The order of a move: the sender makes a bucket `SENT` before the receiver
  makes it `ACTIVE`. So at any moment a bucket is writable on at most one
  shard.
- `storage_ref` / `storage_unref` -- a reference on the whole storage for
  map-reduce, bound to a session, with a deadline. While it exists, no bucket
  is moved. The `vshard.storage.sched` module divides time between such
  references and moves by quotas. `storage_ref_make_with_buckets` additionally
  returns which of the needed buckets have already moved away (partial
  map-reduce).

The `BUCKET_IS_LOCKED` / `TRANSFER_IS_IN_PROGRESS` / `WRONG_BUCKET` errors
contain `destination`, by which the router resets the location of the bucket
and retries the request.

### Reference counters and locks of a range

A range on a shard gets the same counters and flags as `struct bucket_ref`:

```C
struct range_ref_state {
    /** Number of RO refs. */
    uint32_t ro;
    /** Number of RW refs. */
    uint32_t rw;
    /** New RW refs are prohibited, set when the range transfer starts. */
    bool rw_lock;
    /** New RO refs are prohibited, set when the range is sent. */
    bool ro_lock;
};
```

Which references can be taken depending on the state of the range on the shard
(the states will be described in "Rebalancer" in
[documents](13888-builtin-sharding.md#documents), here analogues of the vshard
statuses are used):

| Range state                              | RO  | RW  |
|------------------------------------------|-----|-----|
| ACTIVE                                   | +   | +   |
| READONLY / SENDING (`rw_lock`)           | +   | -   |
| SENT / GARBAGE (`ro_lock`)               | -   | -   |
| RECEIVING                                | -   | -   |
| unknown to the shard                     | -   | -   |

A split and a merge of a range behave like a move for references: a range with
RW references is not split or merged, `rw_lock` is set before the change, and
the old ranges that disappear after the change become unavailable for new
references.

So while an RW reference is held, the range stays active on the shard and its
epoch does not change. While an RO reference is held, the rows of the range
stay on the shard and are readable, but the range can become `SENT`.

> Note: in vshard a bucket is not writable during the whole sending. The
> semantics of references does not require it: a move with a delta can copy
> the bulk of the data without `rw_lock` and set it only before the final delta
> and the commit.

Reads from a read view do not need references: the read view keeps the rows of
the range itself, and whether a range is active is checked by the set of
active ranges in the read view.

### References on replicas

As in vshard, references are local to an instance: each instance of a
replicaset keeps its reference counters in memory, and the `rw_lock` /
`ro_lock` flags are set by the state of the range, which is replicated together
with the range metadata (in vshard -- by a trigger on `_bucket`). So a replica
learns about the start and the end of a move when the corresponding change of
the range state reaches it.

- RO references can be taken on any instance of a replicaset: this is how reads
  from replicas work (`read` in [calling a
  function](#calling-a-function-under-a-range-reference), a SELECT with
  `IPROTO_RANGE_SET` on a replica).
- RW references can be taken only on the master.

The master takes into account the references of replicas (an analogue of
`bucket_test_send` and `bucket_test_gc` in vshard):

- Before moving a range the master waits until the replicas get `rw_lock` (the
  range became `READONLY` / `SENDING`) and have no RW references left. RW
  references on a replica are possible if it was the master recently.
- Before deleting the rows of a sent range (GC) the master waits until the
  replicas get the `SENT` state and checks that no instance of the replicaset
  has RO references on this range. Otherwise the deletion is postponed. So a
  read on a replica that took an RO reference before `SENT` finishes reading
  the rows of the range.

A read on a replica can be stale: a lagging replica can still consider a range
active while the receiver already writes to it. It is the same guarantee as
for any read from a replica in vshard (`callro` / `callre`). Reads that need
the most recent data must go to the master.

References are not transferred on a master change: the RW references of the old
master lose their meaning together with the ability to write on it (the
requests holding them will fail), and its RO references keep working, since it
becomes a replica. The new master starts with empty counters and sets the flags
by the current state of the ranges.

### C API

The API is called from tx, like the `box_*` methods:

```C
enum range_ref_mode {
    /** See bucket_refro(). */
    RANGE_REF_RO,
    /** See bucket_refrw(). */
    RANGE_REF_RW,
};

/** A set of range refs taken together, see box_range_ref(). */
struct range_ref;

/**
 * Take refs of the given mode on ranges of the range group. The refs
 * protect the ranges for all spaces of the group.
 *
 * Refs are taken only on ranges which allow it (see the table above). The
 * rest of the ranges are written to `unavailable`, a set created by the
 * caller (may be NULL if the caller is not interested), and the request
 * should be retried over them on other shards. Known locations of
 * unavailable ranges can be encoded with box_range_hints_encode() (the
 * analogue of `destination` in vshard errors) and are used as hints by
 * the router.
 *
 * The function does not wait: a range with `rw_lock` set is unavailable
 * for RW refs immediately, as with BUCKET_IS_LOCKED in vshard. The router
 * waits for the location update and retries within the request timeout.
 *
 * Ranges unknown to the shard are treated as inactive: they are returned
 * to `unavailable` without a hint. The shard can't tell an id that never
 * existed from a range that was never stored on it, so there is no
 * separate error for unknown ids.
 *
 * Returns NULL and sets diag (ER_READONLY) if RW refs are requested on a
 * non-master instance, or (SHARDING_NOT_BOOTSTRAPPED) if the range group
 * is not bootstrapped. If no refs can be taken, returns an empty
 * range_ref.
 */
struct range_ref *
box_range_ref(uint32_t group_id, enum range_ref_mode mode,
              const struct range_set *ranges, struct range_set *unavailable);

/**
 * Ranges protected by the refs. For RW refs this set is a subset of the
 * active ranges of the group (see box_active_range_set()) while the refs
 * are held, so it can be passed to the `range_set *rs` argument of
 * box_index_* methods. Write methods take no range set: they check the
 * range of the written tuple, which stays active while an RW ref on it
 * is held.
 */
const struct range_set *
box_range_ref_ranges(const struct range_ref *ref);

/**
 * Set a label of the refs: an arbitrary string identifying their holder
 * (for example, an id of a distributed query), shown in monitoring. The
 * string is copied, at most RANGE_REF_LABEL_MAX (64) bytes, a longer one
 * is truncated. Replaces the previous label, if any.
 */
void
box_range_ref_set_label(struct range_ref *ref, const char *label,
                        size_t len);

/**
 * Drop the refs. Wakes up the range transfer (or GC for RO refs)
 * waiting for the counters to become zero, if any.
 */
void
box_range_unref(struct range_ref *ref);
```

References are not bound to a fiber or a transaction: they can be taken in one
fiber and released in another, held across several transactions and yields.
The caller is responsible for releasing them.

An example: executing a part of a large UPDATE on a shard in TDB:

```C
// somewhere in TDB, `query_set` is the range set sent by the router,
// `unavailable` is a set created by the caller, `query_id` is the id
// of the distributed query:
uint32_t group_id;
if (box_range_group_id_by_space(space_id, &group_id) != 0)
    return -1;
struct range_ref *ref = box_range_ref(group_id, RANGE_REF_RW, query_set,
                                      unavailable);
if (ref == NULL)
    return -1;
// Allows finding the refs of the query on all shards.
box_range_ref_set_label(ref, query_id, query_id_len);
const struct range_set *rs = box_range_ref_ranges(ref);
// Update rows in batches, each batch is a separate transaction.
// Ranges from `rs` cannot start moving between batches, so every
// row of these ranges is updated exactly once on this shard.
while (has_more_rows) {
    // Sic: errors are not handled properly to reduce the example length.
    // Anyway, the code shows the idea.
    box_txn_begin();
    // ... box_index_iterator(..., rs) + box_update(...) ...
    box_txn_commit();
}
box_range_unref(ref);
// `unavailable` is returned to the router together with the result,
// the update is retried over these ranges on other shards.
```

### References bound to a session

References can be bound to an IPROTO session to hold them between several
requests of one connection. A shard exports analogues of `storage_ref` /
`storage_ref_check_with_buckets` / `storage_unref`:

```lua
-- Take refs on the ranges and bind them to the current session.
-- `rid` is chosen by the caller, unique within the session.
--
-- opts.timeout -- the lifetime of the refs, see the deadline below.
-- opts.label   -- the label of the refs (see box_range_ref_set_label).
--
-- Returns ids of unavailable ranges together with their known
-- locations (hints).
box.sharding.range_ref(rid, mode, range_group, range_ids, opts)

-- Check that the refs still exist and return which of the given ranges
-- are not covered by them.
box.sharding.range_ref_check(rid, range_ids)

-- Drop the refs.
box.sharding.range_unref(rid)
```

Later requests of the same session access the references by `rid`: from Lua
and via IPROTO -- by calling `box.sharding.call` with `opts.rid` (see [calling
a function under a range
reference](#calling-a-function-under-a-range-reference)), from C -- like this:

```C
/**
 * Find refs bound to the current session by `rid`. Returns NULL and
 * sets diag (RANGE_REF_NOT_FOUND) if there are no such refs (never taken,
 * dropped, expired or taken by another session).
 */
const struct range_ref *
box_session_range_ref(uint64_t rid);
```

As in vshard:

- References are bound to an IPROTO session and are dropped when it
  disconnects.
- References have a deadline (`opts.timeout`), after which the shard drops them
  itself, so that a stuck client does not block balancing. A request accessing
  the references after the deadline gets the `RANGE_REF_NOT_FOUND` error (see
  [error codes](sharded_spaces.md#error-codes)).
- `rid` is unique within a session, not globally.

The difference from vshard: `storage_ref` blocks moves of all buckets of the
storage, even if the request needs only some of them. Here references are taken
only on the needed ranges, so the other ranges of the shard can be moved in
parallel. A reference on the whole shard is a special case with all active
ranges. If long session references start blocking balancing, the quotas of
`vshard.storage.sched` can be adopted.

Internally the functions are implemented via `box_range_ref` /
`box_range_unref`.

### Calling a function under a range reference

An analogue of `vshard.storage.call(bucket_id, mode, func, args)` and
`storage_map`: the shard takes references on ranges, calls the function and
releases the references. It is the only primitive of calling functions under
references, on which the following are built:

- `Router.Call` and `RouterMapCallRW` in go-vshard-router (addressing by
  `range_id`, see "Upgrade from vshard" in
  [documents](13888-builtin-sharding.md#documents));
- `callro` / `callrw` / `callbro` / `callre` / `callbre` of a colocation group
  on the Tarantool router (`router.range_group.<name>`), which knows the
  sharding key of the group and can address a call by it;
- `len`, `map_callrw` / `map_callro` and `atomic_batch` of the Tarantool router
  (see [Lua only](sharded_spaces.md#lua-only)).

```lua
-- Call `func(unpack(args))` on the shard under refs on ranges.
--
-- range_group    -- name or id of the range group of the ranges.
--
-- Exactly one of the following options must be set:
-- opts.key       -- full sharding key, a ref is taken on its range;
-- opts.range_id  -- a ref is taken on the range;
-- opts.range_ids -- refs are taken on all the ranges of the set;
-- opts.rid       -- no refs are taken, the function is called under the
--                   session refs taken by box.sharding.range_ref().
--
-- opts.mode      -- 'read' (RO refs) or 'write' (RW refs, master only).
--                   Not used with opts.rid: the mode of the session refs
--                   applies.
-- opts.label     -- the label of the refs (see box_range_ref_set_label).
--                   Not used with opts.rid: the label of the session refs
--                   applies.
--
-- Returns the function results. If any of the ranges is not available
-- for the requested mode (see the table in "Reference counters and
-- locks of a range"), the function is not called and RANGE_IS_INACTIVE
-- is raised with all such ranges and their hints in the payload, as the
-- write methods do. If the session refs are not found,
-- RANGE_REF_NOT_FOUND is raised.
box.sharding.call(range_group, opts, func, args)
```

- The references are held during the whole execution of the function,
  including yields, and are released after it returns, including on an error.
  Session references (`opts.rid`) are not released after the call.
- The references protect only the given ranges. If the function accesses other
  ranges, it must check them itself (for example, pass them explicitly to the
  `box_*` methods).
- `range_group` chooses the colocation group whose ranges are protected by the
  references: the call requires the group to be bootstrapped. The accesses of
  the function to the data of spaces through `box.*` are checked as usual.
- The function does not get the set of ranges implicitly: if it needs it (for
  example, for the `range_set` option of read methods), the caller passes it in
  `args`.
- The function is called either under references on all requested ranges, or
  not called at all. The caller updates the locations of unavailable ranges and
  retries the call: on this shard -- without them, on other shards -- at the
  new locations.
- The `read` mode works on any instance of a replicaset, so the choice of an
  instance (the master, a replica, balancing) stays on the client side, as in
  vshard. The `write` mode works only on the master.
- The function is called on behalf of the calling user, the privilege to call
  it is checked the same way as for IPROTO_CALL (see "Privileges for sharding"
  in [documents](13888-builtin-sharding.md#documents)).

The names of the `IPROTO_*` keys and of `box.sharding.call` are working names
and will be clarified together with the rest of the public protocol for clients
(see [public API of shards](sharded_spaces.md#public-api-of-shards)). The
format of sets of ranges in `opts.range_ids`, in the arguments of session
references and in the `range_set` option of read methods in Lua will also be
clarified later.

### Monitoring of references

Monitoring of references must be as detailed as possible: it must show not
only how many references are held on a range, but each reference -- who took
it, when, on which ranges and which move it delays. It is needed to find the
specific request, session or client blocking a stuck move.

A shard keeps all live references (`struct range_ref`) in a common list of the
instance. Adding to and removing from the list is O(1), the data of a
reference (the session, the fiber, the time) is filled on its creation, and the
label is stored in a fixed-size buffer of the reference, so the accounting does
not change the complexity of `box_range_ref` / `box_range_unref`.

#### State of ranges

An analogue of `vshard.storage.buckets_info()` is a method of a colocation
group (see [the group API](range_group.md#api)): ranges belong to a group, and
the manual operations on ranges are methods of the group too:

```lua
-- Ranges of the group stored on the shard with their ref counters and
-- locks.
--
-- opts.range_id -- a single range, all ranges of the group if nil.
box.range_group.<name>:ranges_info(opts)
```

```yaml
tarantool> box.range_group.customers:ranges_info({range_id = 17})
---
- 17:
    id: 17
    range_group: customers
    status: active
    ref_ro: 3                # the number of RO refs on this instance
    ref_rw: 1                # the number of RW refs on this instance
    ro_lock: false
    rw_lock: true
    waiting_refs:            # the operation waiting for refs to be dropped
      operation: move        # move | gc
      mode: rw               # waits for RW refs (move) or RO refs (gc)
      since: 1762858800.12
...
```

Fields:

- `status` -- the state of the range on the shard. The set of states is
  internal and will be clarified together with the move protocol.
- `ref_ro`, `ref_rw`, `ro_lock`, `rw_lock` -- the fields of `struct
  range_ref_state` (see [reference counters and locks of a
  range](#reference-counters-and-locks-of-a-range)).
- `waiting_refs` -- filled if a move or GC of the range waits for references
  to be dropped: which operation waits, for references of which mode and since
  when. Only on the master, which executes moves and GC.

`ranges_info` shows only the references of the instance it is called on. The
references delaying a move or GC on other instances of the replicaset (see
[references on replicas](#references-on-replicas)) are shown by the status of
the balancer and of the GC of ranges, which is described in "Rebalancer" in
[documents](13888-builtin-sharding.md#documents).

#### References

```lua
-- All refs held on the instance.
--
-- opts.range_group -- only refs on ranges of the range group.
-- opts.range_id    -- only refs including the range.
-- opts.session     -- only refs bound to or taken by the session.
-- opts.label       -- only refs with the label.
box.sharding.refs_info(opts)
```

```yaml
tarantool> box.sharding.refs_info({range_id = 17})
---
- id: 1042                   # ref id, unique within the instance
  mode: rw                   # ro | rw
  range_group: customers
  ranges: [17, 18, 25]       # ids of the ranges the ref is taken on
  source: session            # request | call | session | api
  session:
    id: 311
    peer: 10.0.0.15:51234
    user: tdb
  rid: 7                     # only for source = session
  label: report-42           # only if set
  deadline: 1762858830.0     # only for source = session
  created: 1762858799.40
  blocks:                    # ranges whose move or GC waits for the ref
  - range_id: 17
    operation: move
- id: 1043
  mode: ro
  range_group: customers
  ranges: [17]
  source: call
  func: tdb.storage.select   # only for source = call
  fiber: 4021
  session:
    id: 298
    peer: 10.0.0.16:40112
    user: router
  created: 1762858801.03
  blocks: []
...
```

Fields:

- `id` -- the reference id, unique within the instance.
- `mode`, `range_group`, `ranges` -- the mode of the reference, the colocation
  group and the ranges protected by the reference (`box_range_ref_ranges`).
- `source` -- where the reference is taken:
  - `request` -- inside the handling of an IPROTO request by the core (for
    example, a SELECT with `IPROTO_RANGE_SET`);
  - `call` -- `box.sharding.call`, with the name of the called function in
    `func`;
  - `session` -- `box.sharding.range_ref`, with `rid` and `deadline`;
  - `api` -- `box_range_ref` from the code of a module or an application (for
    example, TDB).
- `session` -- the session where the reference is taken (for `session` -- the
  one it is bound to): the id, the client address and the user. Absent for
  references taken outside a session (for example, from a background fiber).
- `fiber` -- the fiber that took the reference (except `session`, whose
  reference outlives the fiber).
- `label` -- the label set by the holder of the reference (see
  `box_range_ref_set_label`, `opts.label` of `box.sharding.range_ref` and
  `box.sharding.call`). It identifies the holder beyond the session and the
  fiber: for example, a distributed query of TDB takes references on several
  shards from several fibers, and its id as the label allows finding all of
  them with `opts.label` and the query itself in TDB.
- `created` -- the time the reference was created.
- `blocks` -- the ranges of this reference whose move or GC currently waits for
  references to be dropped. A non-empty `blocks` of a long-living reference is
  the main sign of a client delaying balancing. Only on the master, which
  executes moves and GC: the references of replicas delaying them are shown
  by the status of the balancer and of the GC of ranges (see [state of
  ranges](#state-of-ranges)).

The list contains all references, including the short references of single
requests, so it can be large; the `opts` filters allow limiting the output.

#### Metrics

The aggregates of references are exported to metrics (without per-reference
and per-range series, so as not to inflate the number of series):

- the number of references by mode and `source`;
- the age of the oldest reference by mode and `source`;
- the number of ranges with `rw_lock` and `ro_lock`;
- the number of moves and GCs waiting for references to be dropped, and the
  maximum waiting time.

Moves and GC waiting for references to be dropped are shown in the status of
the balancer and of the GC of ranges (see "Rebalancer" in
[documents](13888-builtin-sharding.md#documents)).
