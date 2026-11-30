/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "lib/ann/ann_backend.h"
#include "lib/ann/ann_usearch.h"
#include "lib/ann/ann_vector.h"
#include "lib/ann/ann_hnsw.h"
#include "box/ann_memory.h"

#include <cstddef>
#include <cstdlib>
#include <cstring>

#include "trivia/util.h"

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"
#include "ann_test_utils.h"

static void
test_validation(void)
{
	header();
	plan(9);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_hnsw_config options = {1, 8, 8};
	struct ann_config config = {2, ANN_COSINE, &options};
	struct ann_backend *backend = nullptr;
	is(ops->create(&config, &memory, &backend), ANN_INVALID,
	   "connectivity must allow at least two neighbors");
	options = {2, 0, 8};
	is(ops->create(&config, &memory, &backend), ANN_INVALID,
	   "construction width must be positive");
	options = {2, 8, 0};
	is(ops->create(&config, &memory, &backend), ANN_INVALID,
	   "search width must be positive");
	options = {2, 8, 8};
	owner.fail_at = owner.calls + 1;
	is(ops->create(&config, &memory, &backend), ANN_OUT_OF_MEMORY,
	   "backend creation propagates allocation failure");
	is(backend, nullptr, "failed creation clears the output");
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float zero[] = {0, 0}, value[] = {1, 0};
	struct ann_change *change;
	is(prepare_insert(ops, backend, 1, value, 1, &change), ANN_INVALID,
	   "reject coordinates of the wrong dimension");
	is(prepare_insert(ops, backend, 1, zero, 2, &change), ANN_INVALID,
	   "cosine insertion rejects a zero vector");
	is(change, nullptr, "invalid coordinates leave no pending change");
	fail_unless(insert(ops, backend, 1, value) == ANN_OK);
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "validation and retry leave no allocations");
	check_plan();
	footer();
}

static void
test_lookup_collisions(void)
{
	header();
	plan(4);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	/* Labels 9, 19, and 33 wrap from bucket 7 around label 10 at home. */
	uint64_t labels[] = {9, 19, 10, 33};
	float v[] = {1, 2};
	for (uint64_t label : labels)
		fail_unless(insert(ops, backend, label, v) == ANN_OK);
	fail_unless(ops->set_live(backend, 9, false) == ANN_OK);
	is(ops->reclaim(backend, 9), ANN_OK, "remove head of probe chain");
	ok(!ops->contains(backend, 9) && ops->is_live(backend, 19) &&
	   ops->is_live(backend, 10) && ops->is_live(backend, 33),
	   "deletion keeps wrapped and undisplaced labels reachable");
	fail_unless(ops->reserve(backend, 32) == ANN_OK);
	ok(!ops->contains(backend, 9) && ops->contains(backend, 19) &&
	   ops->contains(backend, 10) && ops->contains(backend, 33),
	   "rehash skips the reclaimed slot");

	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release the lookup table");
	check_plan();
	footer();
}

static uint64_t
test_now(void *)
{
	return 1;
}

static void
test_destroy_pending(void)
{
	header();
	plan(3);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float v[] = {1, 2};

	struct ann_change *outer, *inner;
	fail_unless(prepare_insert(ops, backend, 19, v, 2, &outer) ==
		    ANN_OK);
	struct ann_search_control control = {};
	control.deadline_ns = 1;
	control.work_limit = 1;
	control.now_ns = test_now;
	is(ops->apply(outer, &control), ANN_TIMEOUT,
	   "expired deadline leaves an insertion pending for retry");
	fail_unless(!ops->contains(backend, 19));
	fail_unless(ops->apply(outer, nullptr) == ANN_OK);
	is(ops->apply(outer, nullptr), ANN_INVALID, "cannot apply twice");
	fail_unless(prepare_insert(ops, backend, 9, v, 2, &inner) ==
		    ANN_OK);
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "destroy releases both applied and prepared changes");
	check_plan();
	footer();
}

static void
test_nested_updates(void)
{
	header();
	plan(9);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct ann_config config = {2, ANN_L2, nullptr};
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float first[] = {1, 0}, second[] = {2, 0};
	struct ann_change *outer;
	fail_unless(prepare_insert(ops, backend, 0, first, 2, &outer) ==
		    ANN_OK);
	fail_unless(ops->apply(outer, nullptr) == ANN_OK);
	struct ann_change *middle;
	fail_unless(prepare_insert(ops, backend, 1, first, 2, &middle) ==
		    ANN_OK);
	fail_unless(ops->apply(middle, nullptr) == ANN_OK);
	fail_unless(insert(ops, backend, UINT64_MAX, second) == ANN_OK);
	size_t calls = owner.calls;
	ops->rollback(middle);
	ops->finish(middle);
	ops->rollback(outer);
	ops->finish(outer);
	is(owner.calls, calls, "nested undo allocates nothing");
	ok(!ops->contains(backend, 0) && !ops->contains(backend, 1),
	   "both rolled-back labels are absent");
	is(ops->reserve(backend, 16), ANN_OK, "rehash the label lookup");
	ok(ops->is_live(backend, UINT64_MAX), "inner label survives rehash");
	struct ann_backend_stats stats;
	ops->stat(backend, &stats);
	is(stats.live, 1, "only the inner label remains live");

	fail_unless(ops->set_live(backend, UINT64_MAX, false) == ANN_OK);
	is(insert(ops, backend, UINT64_MAX, first), ANN_EXISTS,
	   "a hidden label still identifies its original slot");
	fail_unless(ops->set_live(backend, UINT64_MAX, true) == ANN_OK);

	fail_unless(prepare_insert(ops, backend, 0, first, 2, &outer) ==
		    ANN_OK);
	fail_unless(ops->apply(outer, nullptr) == ANN_OK);
	fail_unless(ops->set_live(backend, 0, false) == ANN_OK);
	ops->rollback(outer);
	ops->finish(outer);
	ops->stat(backend, &stats);
	is(stats.live, 1, "undo of a hidden insert preserves the live count");
	ok(!ops->contains(backend, 0) && ops->is_live(backend, UINT64_MAX),
	   "undo leaves the committed label visible");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "all owners are balanced");
	check_plan();
	footer();
}

static void
test_reserve_failure(void)
{
	header();
	plan(6);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float v[] = {1, 2};
	fail_unless(insert(ops, backend, 1, v) == ANN_OK);
	struct ann_backend_stats before, after;
	ops->stat(backend, &before);
	for (size_t i = 1; i <= 2; ++i) {
		owner.fail_at = owner.calls + i;
		is(ops->reserve(backend, 16), ANN_OUT_OF_MEMORY,
		   "fail growing metadata allocation %zu", i);
		ops->stat(backend, &after);
		ok(after.capacity == before.capacity &&
		   owner.bytes == before.resident_bytes &&
		   ops->is_live(backend, 1),
		   "growth failure %zu leaves the old lookup intact", i);
	}
	owner.fail_at = 0;
	is(ops->reserve(backend, 16), ANN_OK, "retry metadata growth");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release grown metadata");
	check_plan();
	footer();
}

static void
test_lifecycle(const struct ann_backend_ops *ops)
{
	header();
	plan(16);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "%s creates", ops->name);
	float first[] = {1, 0};
	float second[] = {10, 0};
	is(insert(ops, backend, 11, first), ANN_OK, "first insert");
	is(insert(ops, backend, 22, second), ANN_OK, "second insert");
	ok(ops->is_live(backend, 11), "inserted graph label is live");
	struct ann_backend_stats stats;
	ops->stat(backend, &stats);
	ok(stats.live == 2 && stats.resident_bytes == owner.bytes,
	   "all backend allocations appear in resident memory");
	size_t alloc_before = owner.calls;
	is(ops->set_live(backend, 11, false), ANN_OK,
	   "existing label deactivates without preparation");
	ok(!ops->is_live(backend, 11), "deactivated graph label is not live");
	is(ops->set_live(backend, 11, true), ANN_OK,
	   "existing label reactivates without preparation");
	ok(ops->is_live(backend, 11), "reactivated graph label is live");
	is(ops->set_live(backend, 33, false), ANN_NOT_FOUND,
	   "unknown label cannot change visibility");
	ok(owner.calls == alloc_before,
	   "visibility compensation makes no allocations");
	is(ops->set_live(backend, 11, false), ANN_OK, "retire the label");
	is(ops->reclaim(backend, 11), ANN_OK,
	   "visibility GC releases the retired label");
	ok(!ops->is_live(backend, 11), "reclaimed graph label is not live");
	is(insert(ops, backend, 11, first), ANN_OK,
	   "released label can be assigned to a new version");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "backend returns every allocation to its owner");
	check_plan();
	footer();
}

static void
test_failed_insert(void)
{
	header();
	plan(6);
	struct owner baseline = {};
	struct ann_memory memory = owner_memory(&baseline);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	float first[] = {1, 0};
	float second[] = {10, 0};
	is(ann_usearch_ops.create(&config, &memory, &backend), ANN_OK,
	   "failure baseline creates");
	is(insert(&ann_usearch_ops, backend, 11, first), ANN_OK,
	   "failure baseline first insert");
	size_t before = baseline.calls;
	is(insert(&ann_usearch_ops, backend, 22, second), ANN_OK,
	   "failure baseline second insert");
	size_t steps = baseline.calls - before;
	ann_usearch_ops.destroy(backend);
	is(baseline.bytes, 0, "failure baseline releases all memory");
	bool consistent = true;
	for (size_t point = 1; point <= steps; ++point) {
		struct owner owner = {};
		memory = owner_memory(&owner);
		backend = nullptr;
		enum ann_status created =
			ann_usearch_ops.create(&config, &memory, &backend);
		fail_unless(created == ANN_OK);
		fail_unless(insert(&ann_usearch_ops, backend, 11, first) ==
			    ANN_OK);
		owner.fail_at = owner.calls + point;
		enum ann_status status = insert(&ann_usearch_ops, backend,
						22, second);
		owner.fail_at = 0;
		if (status != ANN_OUT_OF_MEMORY ||
		    !ann_usearch_ops.is_live(backend, 11) ||
		    ann_usearch_ops.contains(backend, 22))
			consistent = false;
		uint64_t size;
		ann_usearch_ops.reclaimable(backend, &size);
		if (size != 1 ||
		    insert(&ann_usearch_ops, backend, 22, second) != ANN_OK)
			consistent = false;
		ann_usearch_ops.destroy(backend);
		if (owner.bytes != 0 || owner.bad_free != 0)
			consistent = false;
		if (!consistent) {
			diag("insertion failed at allocation %zu", point);
			break;
		}
	}
	ok(steps != 0, "second insert exercises allocations");
	ok(consistent, "allocation failure preserves labels and ownership");
	check_plan();
	footer();
}

static void
test_interrupted_insert(void)
{
	header();
	plan(3);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float first[] = {1, 0}, second[] = {10, 0}, third[] = {20, 0};
	fail_unless(insert(ops, backend, 11, first) == ANN_OK);
	fail_unless(insert(ops, backend, 22, second) == ANN_OK);
	struct ann_change *change;
	struct ann_search_control control = {};
	control.work_limit = UINT64_MAX;
	fail_unless(prepare_insert(ops, backend, 33, third, 2, &change) ==
		    ANN_OK);
	fail_unless(ops->apply(change, &control) == ANN_OK);
	ops->rollback(change);
	ops->finish(change);
	uint64_t cost = control.work_done;
	ok(cost > 1, "building a nonempty graph charges multiple work units");

	uint64_t budget;
	for (budget = 1; budget <= cost; ++budget) {
		control.work_limit = budget;
		control.work_done = 0;
		fail_unless(prepare_insert(ops, backend, 33, third, 2,
					   &change) == ANN_OK);
		enum ann_status status = ops->apply(change, &control);
		bool complete = budget == cost;
		bool valid = status == (complete ? ANN_OK : ANN_WORK_LIMIT) &&
			     control.work_done == budget &&
			     ops->contains(backend, 33) == complete;
		ops->rollback(change);
		ops->finish(change);
		if (!valid || !ops->is_live(backend, 11) ||
		    !ops->is_live(backend, 22) || ops->contains(backend, 33))
			break;
	}
	ok(budget > cost, "publication and retry at each budget (last %llu)",
	   (unsigned long long)budget);
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "interrupted insertions return all allocations");
	check_plan();
	footer();
}

/** Reproduce cancellation at the last poll of a successful write. */
struct late_stop {
	/** Number of polls observed in this write. */
	unsigned count;
	/** Poll that requests cancellation, or zero to allow the write. */
	unsigned stop_at;
};

static bool
stop_at_poll(void *ctx)
{
	auto *stop = static_cast<struct late_stop *>(ctx);
	return ++stop->count == stop->stop_at;
}

static void
test_late_cancel(void)
{
	header();
	plan(5);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	fail_unless(ann_usearch_ops.create(&config, &memory, &backend) ==
		    ANN_OK);
	float first[] = {1, 0}, second[] = {10, 0};
	fail_unless(insert(&ann_usearch_ops, backend, 11, first) == ANN_OK);
	struct late_stop stop = {};
	struct ann_search_control control = {};
	control.work_limit = 100000;
	control.should_stop = stop_at_poll;
	control.ctx = &stop;
	struct ann_change *change = nullptr;
	fail_unless(prepare_insert(&ann_usearch_ops, backend, 22, second, 2,
				   &change) == ANN_OK);
	is(ann_usearch_ops.apply(change, &control), ANN_OK,
	   "successful graph write records every poll");
	ann_usearch_ops.rollback(change);
	ann_usearch_ops.finish(change);
	unsigned last_poll = stop.count;
	ok(last_poll > 1, "graph construction polls after its initial check");

	stop = {0, last_poll};
	control.work_done = 0;
	fail_unless(prepare_insert(&ann_usearch_ops, backend, 22, second, 2,
				   &change) == ANN_OK);
	is(ann_usearch_ops.apply(change, &control), ANN_STOPPED,
	   "late cancellation restores the graph before returning");
	size_t calls = owner.calls;
	ann_usearch_ops.rollback(change);
	ann_usearch_ops.finish(change);
	ok(owner.calls == calls && !ann_usearch_ops.contains(backend, 22),
	   "late cancellation leaves allocation-free rollback and no new label");

	uint64_t size;
	ann_usearch_ops.reclaimable(backend, &size);
	bool restored = size == 1 && ann_usearch_ops.is_live(backend, 11);
	ann_usearch_ops.destroy(backend);
	ok(restored && owner.bytes == 0 && owner.bad_free == 0,
	   "rollback restores the original graph and releases all allocations");
	check_plan();
	footer();
}

static void
test_rollback_no_alloc(void)
{
	header();
	plan(8);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	is(ann_usearch_ops.create(&config, &memory, &backend), ANN_OK,
	   "rollback backend creates");
	float first[] = {1, 0};
	float second[] = {10, 0};
	is(insert(&ann_usearch_ops, backend, 11, first), ANN_OK,
	   "rollback baseline insert");
	struct ann_change *change = nullptr;
	is(prepare_insert(&ann_usearch_ops, backend, 22,
			  second, 2, &change), ANN_OK,
	   "rollback insertion prepares");
	is(ann_usearch_ops.apply(change, nullptr), ANN_OK,
	   "rollback insertion mutates graph");
	struct ann_backend_stats stats;
	ann_usearch_ops.stat(backend, &stats);
	ok(stats.resident_bytes == owner.bytes &&
	   stats.graph_bytes + stats.lookup_bytes ==
	   stats.resident_bytes, "account for graph storage and undo");
	size_t calls = owner.calls;
	owner.fail_at = calls + 1;
	ann_usearch_ops.rollback(change);
	ann_usearch_ops.rollback(change);
	ann_usearch_ops.finish(change);
	is(owner.calls, calls, "rollback and finish allocate nothing");
	ann_usearch_ops.stat(backend, &stats);
	ok(stats.resident_bytes == owner.bytes,
	   "rollback releases the second vector and its undo record");
	ann_usearch_ops.destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "rolled-back graph releases all memory");
	check_plan();
	footer();
}

static void
test_growth_and_retire(void)
{
	header();
	plan(5);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_hnsw_config algorithm = {8, 32, 64};
	struct ann_config config = {2, ANN_L2, &algorithm};
	struct ann_backend *backend = nullptr;
	is(ann_usearch_ops.create(&config, &memory, &backend), ANN_OK,
	   "growth backend creates with HNSW options");
	bool inserted = true;
	for (uint64_t i = 0; i < 128; ++i) {
		float vector[] = {(float)i, (float)(i % 3)};
		if (insert(&ann_usearch_ops, backend, i + 1, vector) !=
		    ANN_OK) {
			inserted = false;
			break;
		}
	}
	ok(inserted, "128 vectors grow graph and lookup");
	bool retired = true;
	for (uint64_t label = 2; label <= 128; label += 2) {
		if (ann_usearch_ops.set_live(backend, label, false) != ANN_OK) {
			retired = false;
			break;
		}
	}
	ok(retired, "64 versions retire after graph growth");
	struct ann_backend_stats stats;
	ann_usearch_ops.stat(backend, &stats);
	ok(stats.live == 64 && stats.retired == 64 &&
	   stats.resident_bytes == owner.bytes,
	   "growth and tombstones remain charged");
	ann_usearch_ops.destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "grown graph releases every allocation");
	check_plan();
	footer();
}

static void
test_shared_memtx_quota(void)
{
	header();
	plan(8);
	struct quota quota;
	quota_init(&quota, 1024 * 1024);
	struct ann_quota_memory older_owner, newer_owner;
	ann_quota_memory_create(&older_owner, &quota);
	ann_quota_memory_create(&newer_owner, &quota);
	struct ann_memory older_memory = ann_quota_memory_bind(&older_owner);
	struct ann_memory newer_memory = ann_quota_memory_bind(&newer_owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *older = nullptr, *newer = nullptr;
	is(ann_usearch_ops.create(&config, &older_memory, &older), ANN_OK,
	   "older graph creates under memtx quota");
	is(ann_usearch_ops.create(&config, &newer_memory, &newer), ANN_OK,
	   "newer graph creates under same quota");
	float vector[] = {1, 2};
	is(insert(&ann_usearch_ops, older, 11, vector), ANN_OK,
	   "older graph grows under quota");
	is(insert(&ann_usearch_ops, newer, 22, vector), ANN_OK,
	   "newer graph grows under quota");
	ok(quota_used(&quota) > 0 && older_owner.blocks > 0 &&
	   newer_owner.blocks > 0, "both owners charge shared quota");
	ann_usearch_ops.destroy(older);
	is(older_owner.blocks, 0, "old graph releases its quota charge");
	ann_usearch_ops.destroy(newer);
	ok(older_owner.blocks == 0 && newer_owner.blocks == 0,
	   "both graph owners release every allocation");
	is(quota_used(&quota), 0, "memtx quota returns to zero");
	check_plan();
	footer();
}

static void
test_quota_exhaustion(void)
{
	header();
	plan(8);
	struct quota quota;
	quota_init(&quota, 1024 * 1024);
	struct ann_quota_memory owner;
	ann_quota_memory_create(&owner, &quota);
	struct ann_memory memory = ann_quota_memory_bind(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	is(ann_usearch_ops.create(&config, &memory, &backend), ANN_OK,
	   "quota-limited graph creates");
	float first[] = {1, 0};
	float second[] = {2, 0};
	is(insert(&ann_usearch_ops, backend, 11, first), ANN_OK,
	   "baseline insertion succeeds");
	size_t charged = quota_used(&quota);
	is(quota_set(&quota, charged), (ssize_t)charged,
	   "quota shrinks to current charge");
	is(insert(&ann_usearch_ops, backend, 22, second), ANN_OUT_OF_MEMORY,
	   "next insertion fails at quota boundary");
	is(quota_used(&quota), charged,
	   "failed insertion returns temporary charges");
	is(quota_set(&quota, 1024 * 1024), 1024 * 1024,
	   "quota limit is restored");
	is(insert(&ann_usearch_ops, backend, 22, second), ANN_OK,
	   "insertion succeeds after quota restoration");
	ann_usearch_ops.destroy(backend);
	ok(owner.blocks == 0 && quota_used(&quota) == 0,
	   "destruction returns every quota charge");
	check_plan();
	footer();
}

static void
test_shared_coordinates(void)
{
	header();
	plan(11);
	struct owner coordinates = {}, old_owner = {}, new_owner = {};
	struct ann_memory shared_memory = owner_memory(&coordinates);
	struct ann_memory old_memory = owner_memory(&old_owner);
	struct ann_memory new_memory = owner_memory(&new_owner);
	float data[] = {1, 2};
	struct ann_vector *vector =
		ann_vector_new(&shared_memory, data, 2);
	ok(vector != nullptr, "shared vector allocates once");
	size_t bytes = coordinates.bytes;
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *old = nullptr, *fresh = nullptr;
	is(ann_usearch_ops.create(&config, &old_memory, &old), ANN_OK,
	   "old graph creates");
	is(ann_usearch_ops.create(&config, &new_memory, &fresh), ANN_OK,
	   "new graph creates");
	struct ann_backend *backends[] = {old, fresh};
	for (auto *graph : backends) {
		struct ann_change *change = nullptr;
		enum ann_status status = ann_usearch_ops.prepare_shared(
			graph, 1, vector, &change);
		is(status, ANN_OK,
		   "shared insertion prepares without copying coordinates");
		is(ann_usearch_ops.apply(change, nullptr), ANN_OK,
		   "shared insertion applies");
		ann_usearch_ops.finish(change);
	}
	uint64_t size = 0;
	ok(ann_usearch_ops.reclaimable(fresh, &size) == 0 && size == 1,
	   "constant-time maintenance counters describe the graph");
	is(coordinates.bytes, bytes, "both graphs share one coordinate owner");
	ann_vector_unref(vector);
	ann_usearch_ops.destroy(old);
	ok(old_owner.bytes == 0 && new_owner.bytes != 0 &&
	   coordinates.bytes == bytes,
	   "destroying the old graph releases only its own allocations");
	ann_usearch_ops.destroy(fresh);
	ok(coordinates.bytes == 0 && new_owner.bytes == 0 &&
	   coordinates.bad_free == 0 && old_owner.bad_free == 0 &&
	   new_owner.bad_free == 0,
	   "last graph releases coordinates through their original owner");
	check_plan();
	footer();
}

static void
release_borrowed(void *ctx)
{
	++*(unsigned *)ctx;
}

static void
test_borrowed_coordinates(enum ann_metric metric)
{
	header();
	plan(10);
	struct owner coordinates = {}, graphs = {};
	struct ann_memory memory = owner_memory(&coordinates);
	struct ann_memory graph_memory = owner_memory(&graphs);
	unsigned released = 0;
	alignas(float) unsigned char packed[] = {0xff, 0, 0, 128, 63,
						 0, 0, 0, 64};
	struct ann_vector *vector = ann_vector_borrow(
		&memory, packed + 1, 2, &released, release_borrowed);
	ok(vector != nullptr && ann_vector_is_borrowed(vector),
	   "unaligned packed coordinates can be borrowed");
	is(ann_vector_data(vector), packed + 1,
	   "coordinate pointer is not copied");
	is(coordinates.bytes, ann_vector_overhead(),
	   "only a lifetime header is allocated");
	struct ann_config config = {2, metric, nullptr};
	struct ann_backend *backend = nullptr;
	is(ann_usearch_ops.create(&config, &graph_memory, &backend), ANN_OK,
	   "packed graph creates");
	float first[] = {-1, -2}, next[] = {3, 1};
	is(insert(&ann_usearch_ops, backend, 2, first), ANN_OK,
	   "insert a native neighbor for the borrowed vector");
	struct ann_change *change = nullptr;
	is(ann_usearch_ops.prepare_shared(backend, 1, vector, &change), ANN_OK,
	   "packed insertion prepares");
	is(ann_usearch_ops.apply(change, nullptr), ANN_OK,
	   "packed insertion applies");
	ann_usearch_ops.finish(change);
	ann_vector_unref(vector);
	is(released, 0, "graph retains the external owner");
	is(insert(&ann_usearch_ops, backend, 3, next), ANN_OK,
	   "score the borrowed neighbor while inserting a native vector");
	ann_usearch_ops.destroy(backend);
	ok(released == 1 && coordinates.bytes == 0 && graphs.bytes == 0,
	   "last graph releases external storage exactly once");
	check_plan();
	footer();
}

int
main(void)
{
	plan(17);
	test_validation();
	test_lookup_collisions();
	test_destroy_pending();
	test_nested_updates();
	test_reserve_failure();
	test_lifecycle(ann_backend_find("flat"));
	test_lifecycle(&ann_usearch_ops);
	test_failed_insert();
	test_interrupted_insert();
	test_late_cancel();
	test_rollback_no_alloc();
	test_growth_and_retire();
	test_shared_memtx_quota();
	test_quota_exhaustion();
	test_shared_coordinates();
	test_borrowed_coordinates(ANN_L2);
	test_borrowed_coordinates(ANN_COSINE);
	return check_plan();
}
