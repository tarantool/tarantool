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
#include <pthread.h>

#include "trivia/util.h"

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"
#include "ann_test_utils.h"

static enum ann_status
search(const struct ann_backend_ops *ops, struct ann_backend *backend,
       const float *query, struct ann_candidate *out,
       uint32_t *count)
{
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 2;
	opts.query_dimension = 2;
	opts.control = &control;
	return ops->search(backend, query, &opts, out, count);
}

static bool
accept_odd_label(uint64_t label, const struct ann_vector *, void *)
{
	return (label & 1) != 0;
}

/** Count calls for the reclaimed label, which must bypass the filter. */
static bool
accept_retained_odd_label(uint64_t label, const struct ann_vector *vector,
			  void *ctx)
{
	if (label == 3)
		++*static_cast<unsigned *>(ctx);
	return accept_odd_label(label, vector, nullptr);
}

static void
test_filtered_topk(const struct ann_backend_ops *ops)
{
	header();
	plan(3);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	is(ops->create(&config, &memory, &backend), ANN_OK,
	   "filtered reference backend creates");
	for (uint64_t label = 1; label <= 80; ++label) {
		float vector[] = {(float)label, 0};
		fail_unless(insert(ops, backend, label, vector) == ANN_OK);
	}
	unsigned reclaimed_calls = 0;
	struct ann_filter filter = {accept_retained_odd_label,
				    &reclaimed_calls};
	struct ann_search_control control = {};
	control.work_limit = 1000000;
	struct ann_hnsw_search_opts algorithm = {128, nullptr, nullptr};
	struct ann_search_opts opts = {};
	opts.candidate_limit = 10;
	opts.query_dimension = 2;
	opts.filter = &filter;
	opts.control = &control;
	if (ops == &ann_usearch_ops)
		opts.algorithm = &algorithm;
	float query[] = {0, 0};
	struct ann_candidate found[10];
	uint32_t count = 0;
	fail_unless(ops->set_live(backend, 3, false) == ANN_OK);
	fail_unless(ops->reclaim(backend, 3) == ANN_OK);
	fail_unless(ops->set_live(backend, 5, false) == ANN_OK);
	bool matches = ops->search(backend, query, &opts, found, &count) ==
		       ANN_OK && count == 10 && reclaimed_calls == 0;
	for (uint32_t i = 0; matches && i < count; ++i) {
		uint64_t label = i == 0 ? 1 : 2 * i + 3;
		matches = found[i].label == label &&
			  found[i].distance == (double)(label * label);
	}
	ok(matches, "filter sees retired rows and skips reclaimed rows");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "filtered search releases all memory");
	check_plan();
	footer();
}

/** Labels with the same tens digit represent one result identity. */
static int
compare_tied_labels(const struct ann_candidate *a,
		    const struct ann_candidate *b, void *ctx)
{
	(void)ctx;
	uint64_t left = a->label / 10, right = b->label / 10;
	return (left > right) - (left < right);
}

static int
count_tied_comparisons(const struct ann_candidate *a,
		       const struct ann_candidate *b, void *ctx)
{
	++*static_cast<unsigned *>(ctx);
	return compare_tied_labels(a, b, nullptr);
}

static void
test_exhaustive_ordered_search(void)
{
	header();
	plan(5);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	/* The 80 initial landmarks span two metric batches of up to 64. */
	struct ann_hnsw_config hnsw = {80, 80, 96};
	struct ann_config config = {2, ANN_L2, &hnsw};
	struct ann_backend *backend = nullptr;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	for (unsigned i = 0; i < 96; ++i) {
		unsigned identity = 23 - i / 4;
		uint64_t label = identity * 10 + i % 4 + 1;
		float vector[] = {(float)(identity % 3), 0};
		fail_unless(insert(ops, backend, label, vector) == ANN_OK);
	}
	unsigned comparisons = 0;
	struct ann_hnsw_search_opts algorithm = {
		96, count_tied_comparisons, &comparisons,
	};
	struct ann_search_control control = {};
	control.work_limit = 1000000;
	struct ann_filter filter = {accept_odd_label, nullptr};
	struct ann_search_stats stats = {};
	struct ann_search_opts opts = {};
	struct ann_candidate found[11];
	opts.candidate_limit = lengthof(found);
	opts.query_dimension = 2;
	opts.filter = &filter;
	opts.control = &control;
	opts.algorithm = &algorithm;
	opts.stats = &stats;
	float query[] = {0, 0};
	uint32_t count = 0;
	is(ops->search(backend, query, &opts, found, &count), ANN_OK,
	   "complete the ordered walk across metric batches");
	is(stats.computed_distances, 96, "score every physical version");
	bool matches = count == lengthof(found);
	for (uint32_t i = 0; matches && i < count; ++i) {
		uint64_t identity = i < 8 ? 3 * i : 1 + 3 * (i - 8);
		matches = found[i].label % 2 == 1 &&
			  found[i].label / 10 == identity &&
			  found[i].distance == (i < 8 ? 0 : 1);
	}
	ok(matches, "rank distinct accepted identities by distance and key");
	opts.candidate_limit = 1;
	control.work_done = 0;
	comparisons = 0;
	ok(ops->search(backend, query, &opts, found, &count) == ANN_OK &&
	   count == 1 && found[0].label / 10 == 0 && comparisons <= 96,
	   "full-width top-1 uses linear tie comparisons");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release graph storage");
	check_plan();
	footer();
}

static void
test_ranked_topk(void)
{
	header();
	plan(8);
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_hnsw_config hnsw = {4, 4, 1};
	struct ann_config config = {2, ANN_L2, &hnsw};
	struct ann_backend *backend = nullptr;
	const auto *ops = &ann_usearch_ops;
	is(ops->create(&config, &memory, &backend), ANN_OK, "create graph");
	float nearest[] = {0, 0}, next[] = {1, 0};
	struct ann_hnsw_search_opts algorithm = {
		1, compare_tied_labels, nullptr,
	};
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 2;
	opts.query_dimension = 2;
	opts.control = &control;
	opts.algorithm = &algorithm;
	struct ann_candidate found[2];
	uint32_t count;
	float distant[] = {100, 0};
	fail_unless(insert(ops, backend, 11, nearest) == ANN_OK);
	fail_unless(insert(ops, backend, 23, distant) == ANN_OK);
	fail_unless(insert(ops, backend, 32, next) == ANN_OK);
	fail_unless(insert(ops, backend, 13, nearest) == ANN_OK);
	fail_unless(insert(ops, backend, 34, next) == ANN_OK);
	fail_unless(insert(ops, backend, 15, nearest) == ANN_OK);
	struct ann_backend *snapshot = nullptr;
	fail_unless(ops->snapshot(backend, &memory, &snapshot) == ANN_OK);
	struct ann_filter filter = {accept_odd_label, nullptr};
	opts.filter = &filter;
	struct ann_memory scratch = memory;
	scratch.alloc = [](void *ctx, size_t size) -> void * {
		return size > 4096 ? nullptr : owner_alloc(ctx, size);
	};
	opts.memory = &scratch;
	struct ann_backend *roots[] = {backend, snapshot};
	for (auto *root : roots) {
		const char *name = root == snapshot ? "snapshot" : "writer";
		algorithm.expansion = 1;
		opts.candidate_limit = lengthof(found);
		ok(ops->search(root, nearest, &opts, found, &count) == ANN_OK &&
		   count == 2 && found[0].label / 10 == 1 &&
		   found[0].distance == 0 && found[1].label == 23 &&
		   found[1].distance == 10000,
		   "%s finds distinct matches at minimum breadth", name);
		algorithm.expansion = 8192;
		ok(ops->search(root, nearest, &opts, found, &count) == ANN_OK &&
		   count == 2 && found[0].label / 10 == 1 &&
		   found[1].label == 23,
		   "%s bounds scratch for a wide search", name);
		struct ann_candidate wide[1024];
		opts.candidate_limit = lengthof(wide);
		algorithm.expansion = 1;
		ok(ops->search(root, nearest, &opts, wide, &count) == ANN_OK &&
		   count == 2 && wide[0].label / 10 == 1 &&
		   wide[1].label == 23,
		   "%s bounds scratch for an oversized top-k", name);
	}
	ops->destroy(snapshot);
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release graph");
	check_plan();
	footer();
}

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
	plan(10);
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

	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(search(ops, backend, second, found, &count) == ANN_OK &&
	   count == 1 && found[0].label == UINT64_MAX && found[0].distance == 0,
	   "search reaches the committed inner vector after both rollbacks");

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

/** External GC grants reuse only after a label leaves every visible view. */
static bool
reclaim_label(struct ann_backend *backend, uint64_t label)
{
	return ann_usearch_ops.set_live(backend, label, false) == ANN_OK &&
		ann_usearch_ops.reclaim(backend, label) == ANN_OK;
}

static void
test_grow_with_reclaimed_slots(void)
{
	header();
	plan(7);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float v[] = {1, 2};
	for (uint64_t label = 1; label <= 4; ++label)
		fail_unless(insert(ops, backend, label, v) == ANN_OK);
	fail_unless(reclaim_label(backend, 1) && reclaim_label(backend, 3));
	fail_unless(ops->set_live(backend, 2, false) == ANN_OK);
	struct ann_backend_stats before, after;
	ops->stat(backend, &before);
	uint64_t size;
	for (size_t i = 1; i <= 2; ++i) {
		owner.fail_at = owner.calls + i;
		is(ops->reserve(backend, 16), ANN_OUT_OF_MEMORY,
		   "fail growing metadata allocation %zu", i);
		ops->stat(backend, &after);
		ok(after.capacity == before.capacity &&
		   owner.bytes == before.resident_bytes &&
		   ops->reclaimable(backend, &size) == 2 && size == 4 &&
		   ops->contains(backend, 2) && ops->is_live(backend, 4),
		   "growth failure %zu preserves labels and free slots", i);
	}
	owner.fail_at = 0;
	fail_unless(ops->reserve(backend, 16) == ANN_OK);
	struct ann_change *change;
	float next[] = {5, 6}, other[] = {6, 6};
	fail_unless(prepare_insert(ops, backend, 5, next, 2, &change) ==
		    ANN_OK);
	fail_unless(ops->apply(change, nullptr) == ANN_OK);
	fail_unless(ops->reserve(backend, 32) == ANN_OK);
	fail_unless(ops->set_live(backend, 2, true) == ANN_OK);
	fail_unless(insert(ops, backend, 6, other) == ANN_OK);
	ops->rollback(change);
	ops->finish(change);
	ok(ops->reclaimable(backend, &size) == 1 && size == 4 &&
	   !ops->contains(backend, 5) && ops->is_live(backend, 6),
	   "rollback returns only the slot of the outer replacement");
	fail_unless(insert(ops, backend, 5, next) == ANN_OK);
	struct ann_candidate found[2];
	uint32_t count;
	ok(ops->reclaimable(backend, &size) == 0 && size == 4 &&
	   ops->is_live(backend, 2) && ops->is_live(backend, 4) &&
	   search(ops, backend, next, found, &count) == ANN_OK && count == 2 &&
	   found[0].label == 5 && found[1].label == 6,
	   "both released slots survive growth and rollback");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release grown metadata");
	check_plan();
	footer();
}

static void
test_lifecycle(const struct ann_backend_ops *ops)
{
	header();
	plan(24);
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
	struct ann_candidate found[2];
	uint32_t count = 0;
	is(search(ops, backend, first, found, &count), ANN_OK,
	   "search succeeds");
	ops->stat(backend, &stats);
	is(stats.resident_bytes, owner.bytes,
	   "search releases temporary buffers");
	is(count, 2, "two candidates found");
	is(found[0].label, 11, "nearest label is first");
	is(found[0].distance, 0, "nearest distance is zero");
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
	is(search(ops, backend, first, found, &count), ANN_OK,
	   "search after retire succeeds");
	ok(count == 1 && found[0].label == 22,
	   "retired label is excluded");
	is(ops->reclaim(backend, 11), ANN_OK,
	   "visibility GC releases the retired label");
	ok(!ops->is_live(backend, 11), "reclaimed graph label is not live");
	is(insert(ops, backend, 11, first), ANN_OK,
	   "released label can be assigned to a new version");
	ok(search(ops, backend, first, found, &count) == ANN_OK &&
	   count == 2 && found[0].label == 11,
	   "reclaimed graph node does not appear in results");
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
		struct ann_candidate found[2];
		uint32_t count = 0;
		owner.fail_at = 0;
		if (status != ANN_OUT_OF_MEMORY ||
		    search(&ann_usearch_ops, backend, first, found, &count) !=
		    ANN_OK || count != 1 || found[0].label != 11 ||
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
test_search_validation(void)
{
	header();
	plan(7);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float query[] = {1, 0};
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_stats stats = {1, 1, 1};
	struct ann_hnsw_search_opts algorithm = {};
	struct ann_search_opts opts = {};
	opts.query_dimension = 2;
	opts.control = &control;
	opts.algorithm = &algorithm;
	opts.stats = &stats;
	uint32_t count = 9;
	is(ops->search(backend, query, &opts, nullptr, &count), ANN_INVALID,
	   "zero search width is invalid even with no output requested");
	ok(count == 0 && stats.computed_distances == 0 &&
	   stats.expanded_nodes == 0 && stats.restarts == 0,
	   "validation clears the candidate count and traversal counters");
	algorithm.expansion = 8;
	struct ann_memory scratch = memory;
	opts.memory = &scratch;
	scratch.alloc = nullptr;
	is(ops->search(backend, query, &opts, nullptr, &count), ANN_INVALID,
	   "search scratch requires an allocation callback");
	scratch = memory;
	scratch.free = nullptr;
	is(ops->search(backend, query, &opts, nullptr, &count), ANN_INVALID,
	   "search scratch requires a release callback");
	opts.memory = nullptr;
	struct ann_filter filter = {};
	opts.filter = &filter;
	is(ops->search(backend, query, &opts, nullptr, &count), ANN_INVALID,
	   "a filter requires a predicate");
	opts.filter = nullptr;
	opts.candidate_limit = 1;
	struct ann_candidate found;
	ok(ops->search(backend, query, &opts, &found, &count) == ANN_OK &&
	   count == 0 && stats.computed_distances == 0 &&
	   stats.expanded_nodes == 0 && stats.restarts == 0,
	   "search of an empty graph reports no candidates or visits");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release empty graph");
	check_plan();
	footer();
}

/** The backend publishes traversal counters before returning results. */
static bool
stop_after_walk(void *ctx)
{
	auto *stats = static_cast<struct ann_search_stats *>(ctx);
	return stats->computed_distances != 0;
}

static bool
reject_and_stop(uint64_t, const struct ann_vector *, void *ctx)
{
	++*static_cast<unsigned *>(ctx);
	return false;
}

static bool
filter_requested_stop(void *ctx)
{
	return *static_cast<unsigned *>(ctx) != 0;
}

static void
test_interrupted_search(bool ordered)
{
	header();
	plan(7);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float query[] = {1, 0};
	uint64_t labels[] = {11, 12, 21};
	for (uint64_t label : labels)
		fail_unless(insert(ops, backend, label, query) == ANN_OK);
	struct ann_hnsw_search_opts algorithm = {
		2, compare_tied_labels, nullptr,
	};
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_stats stats;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 2;
	opts.query_dimension = 2;
	opts.control = &control;
	opts.algorithm = ordered ? &algorithm : nullptr;
	opts.stats = &stats;
	struct ann_candidate found[2];
	uint32_t count;
	ok(ops->search(backend, query, &opts, found, &count) == ANN_OK &&
	   count == 2 && stats.computed_distances == 3 &&
	   stats.expanded_nodes != 0, "completed walk reports its work");
	uint64_t cost = control.work_done;
	uint64_t budget = 1;
	for (; budget <= cost; ++budget) {
		control.work_limit = budget;
		control.work_done = 0;
		count = 9;
		enum ann_status status =
			ops->search(backend, query, &opts, found, &count);
		bool complete = budget == cost;
		if (status != (complete ? ANN_OK : ANN_WORK_LIMIT) ||
		    count != (complete ? 2u : 0u) ||
		    control.work_done != budget)
			break;
	}
	ok(budget > cost, "search at each work limit (last %llu, ordered %d)",
	   (unsigned long long)budget, (int)ordered);

	control.work_limit = cost;
	control.work_done = 0;
	control.ctx = &stats;
	control.should_stop = stop_after_walk;
	is(ops->search(backend, query, &opts, found, &count), ANN_STOPPED,
	   "stop request after traversal reaches the caller");
	ok(count == 0 && stats.computed_distances == 3 &&
	   stats.expanded_nodes != 0,
	   "late stop keeps traversal counters and publishes no results");

	unsigned calls = 0;
	struct ann_filter filter = {reject_and_stop, &calls};
	opts.filter = &filter;
	control.work_done = 0;
	control.ctx = &calls;
	control.should_stop = filter_requested_stop;
	count = 9;
	is(ops->search(backend, query, &opts, found, &count), ANN_STOPPED,
	   "filter can request a stop during admission");
	ok(calls == 1 && count == 0,
	   "remaining candidates in the batch skip the stopped filter");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release graph");
	check_plan();
	footer();
}

static void
test_failed_search(void)
{
	header();
	plan(4);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner graphs = {}, requests = {};
	struct ann_memory memory = owner_memory(&graphs);
	struct ann_memory scratch = owner_memory(&requests);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend = nullptr;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	float first[] = {1, 0}, second[] = {10, 0};
	fail_unless(insert(ops, backend, 11, first) == ANN_OK);
	fail_unless(insert(ops, backend, 22, second) == ANN_OK);
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 2;
	opts.query_dimension = 2;
	opts.control = &control;
	opts.memory = &scratch;
	struct ann_candidate found[2];
	uint32_t count;
	size_t graph_calls = graphs.calls;
	ok(ops->search(backend, first, &opts, found, &count) == ANN_OK &&
	   count == 2 && requests.calls != 0 && requests.bytes == 0,
	   "search allocates temporary buffers through the request owner");
	size_t steps = requests.calls;
	size_t point = 1;
	for (; point <= steps; ++point) {
		requests.fail_at = requests.calls + point;
		count = 9;
		control.work_done = 0;
		if (ops->search(backend, first, &opts, found, &count) !=
		    ANN_OUT_OF_MEMORY || count != 0 || requests.bytes != 0)
			break;
		requests.fail_at = 0;
		control.work_done = 0;
		if (ops->search(backend, first, &opts, found, &count) !=
		    ANN_OK || count != 2 || found[0].label != 11 ||
		    found[1].label != 22 || requests.bytes != 0)
			break;
	}
	ok(point > steps, "each scratch allocation can fail and retry (%zu)",
	   point);
	is(graphs.calls, graph_calls, "search uses only the request allocator");
	ops->destroy(backend);
	ok(graphs.bytes == 0 && graphs.bad_free == 0 &&
	   requests.bytes == 0 && requests.bad_free == 0,
	   "all allocations return to their original owner");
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
		struct ann_candidate found[2];
		uint32_t count = 0;
		if (search(ops, backend, first, found, &count) != ANN_OK ||
		    count != 2 || found[0].label != 11 || !valid ||
		    !ops->is_live(backend, 11) ||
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

	struct ann_candidate found[2];
	uint32_t count = 0;
	bool restored = search(&ann_usearch_ops, backend, first, found,
			       &count) == ANN_OK &&
		count == 1 && found[0].label == 11;
	ann_usearch_ops.destroy(backend);
	ok(restored && owner.bytes == 0 && owner.bad_free == 0,
	   "search sees the original root and all allocations are released");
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
	plan(6);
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
	float query[] = {64, 1};
	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(search(&ann_usearch_ops, backend, query, found, &count) == ANN_OK &&
	   count > 0 && found[0].label == 65 && found[0].distance == 0,
	   "search finds exact live vector through retired nodes");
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
	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(older_owner.blocks == 0 &&
	   search(&ann_usearch_ops, newer, vector, found, &count) == ANN_OK &&
	   count == 1 && found[0].label == 22,
	   "old graph releases charge while newer remains searchable");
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
	plan(9);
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
	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(search(&ann_usearch_ops, backend, first, found, &count) == ANN_OK &&
	   count == 1 && found[0].label == 11,
	   "failed insertion leaves baseline graph intact");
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
	plan(12);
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
	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(search(&ann_usearch_ops, fresh, data, found, &count) == ANN_OK &&
	   count == 1 && found[0].label == 1, "replacement remains searchable");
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
	plan(11);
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
	float query[] = {1, 2};
	struct ann_candidate found[2];
	uint32_t count = 0;
	ok(search(&ann_usearch_ops, backend, query, found, &count) == ANN_OK &&
	   count == 2 && found[0].label == 1 && found[0].distance == 0,
	   "search reads unaligned little-endian coordinates");
	ann_usearch_ops.destroy(backend);
	ok(released == 1 && coordinates.bytes == 0 && graphs.bytes == 0,
	   "last graph releases external storage exactly once");
	check_plan();
	footer();
}

static void
test_slot_reuse(void)
{
	header();
	plan(6);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	for (uint64_t label = 1; label <= 16; ++label) {
		float vector[] = {(float)label, 0};
		fail_unless(insert(ops, backend, label, vector) == ANN_OK);
	}
	fail_unless(reclaim_label(backend, 16));
	float vector[] = {17, 0};
	struct ann_change *change;
	fail_unless(prepare_insert(ops, backend, 17, vector, 2,
				   &change) == ANN_OK);
	uint64_t size;
	ok(ops->reclaimable(backend, &size) == 0 && size == 16,
	   "prepare reserves the only free slot");
	ops->finish(change);
	ok(ops->reclaimable(backend, &size) == 1 && size == 16,
	   "discarding an unapplied change returns the slot");

	fail_unless(prepare_insert(ops, backend, 17, vector, 2,
				   &change) == ANN_OK);
	ops->rollback(change);
	ops->rollback(change);
	ops->finish(change);
	ok(ops->reclaimable(backend, &size) == 1 && size == 16 &&
	   !ops->contains(backend, 17),
	   "rolling back a reservation twice returns its slot once");

	uint64_t label;
	for (label = 17; label <= 1040; ++label) {
		float next[] = {(float)label, (float)(label % 3)};
		struct ann_candidate found[2];
		uint32_t count;
		if (insert(ops, backend, label, next) != ANN_OK ||
		    search(ops, backend, next, found, &count) != ANN_OK ||
		    count == 0 || found[0].label != label ||
		    found[0].distance != 0 || !reclaim_label(backend, label))
			break;
	}
	ok(label == 1041, "all replacements are searchable (last %llu)",
	   (unsigned long long)label);
	struct ann_backend_stats stats;
	ops->stat(backend, &stats);
	ok(ops->reclaimable(backend, &size) == 1 && size == 16 &&
	   stats.capacity == size && stats.live == 15,
	   "a thousand replacements retain the original slot capacity");
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0,
	   "reused graph returns all allocation charges");
	check_plan();
	footer();
}

static void
test_reuse_failures(bool allocation)
{
	header();
	plan(3);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_hnsw_config hnsw = {2, 8, 8};
	struct ann_config config = {2, ANN_L2, &hnsw};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	for (uint64_t label = 1; label <= 6; ++label) {
		float v[] = {(float)label, 0};
		fail_unless(insert(ops, backend, label, v) == ANN_OK);
	}
	fail_unless(reclaim_label(backend, 3));
	float next[] = {100, 0};
	size_t retained = owner.bytes;
	size_t calls = owner.calls;
	struct ann_search_control control = {};
	control.work_limit = UINT64_MAX;
	struct ann_change *change;
	fail_unless(prepare_insert(ops, backend, 100, next, 2, &change) ==
		    ANN_OK);
	fail_unless(ops->apply(change, &control) == ANN_OK);
	size_t allocations = owner.calls - calls;
	uint64_t cost = control.work_done;
	ops->rollback(change);
	ops->finish(change);
	ok(allocations > 0 && cost > 1, "measure allocation and work costs");

	uint64_t last = allocation ? allocations : cost - 1;
	uint64_t point;
	for (point = 1; point <= last; ++point) {
		owner.fail_at = allocation ? owner.calls + point : 0;
		control.work_done = 0;
		control.work_limit = allocation ? UINT64_MAX : point;
		enum ann_status rc = prepare_insert(ops, backend, 100,
						    next, 2, &change);
		if (rc == ANN_OK)
			rc = ops->apply(change, &control);
		owner.fail_at = 0;
		uint64_t size;
		struct ann_candidate found[2];
		uint32_t count;
		bool valid = rc == (allocation ? ANN_OUT_OF_MEMORY :
				    ANN_WORK_LIMIT) &&
			     ops->reclaimable(backend, &size) ==
				(change == nullptr ? 1u : 0u) && size == 6 &&
			     !ops->contains(backend, 100);
		for (uint64_t label = 1; valid && label <= 6; ++label) {
			if (label == 3)
				continue;
			float query[] = {(float)label, 0};
			rc = search(ops, backend, query, found, &count);
			valid = rc == ANN_OK && count == 2 &&
				found[0].label == label &&
				found[0].distance == 0;
		}
		if (valid && change == nullptr) {
			valid = prepare_insert(ops, backend, 100, next, 2,
					       &change) == ANN_OK;
		}
		if (valid) {
			valid = ops->apply(change, nullptr) == ANN_OK &&
				search(ops, backend, next, found, &count) ==
				ANN_OK && count == 2 && found[0].label == 100 &&
				found[0].distance == 0;
		}
		calls = owner.calls;
		ops->rollback(change);
		ops->rollback(change);
		ops->finish(change);
		if (!valid || calls != owner.calls || retained != owner.bytes ||
		    ops->reclaimable(backend, &size) != 1 || size != 6 ||
		    ops->contains(backend, 100) || ops->contains(backend, 3))
			break;
	}
	ok(point > last, "retry and rollback at every %s (last %llu of %llu)",
	   allocation ? "allocation" : "work budget", (unsigned long long)point,
	   (unsigned long long)last);
	ops->destroy(backend);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release the graph");
	check_plan();
	footer();
}

/** Drop the caller's reference so only the change and graph own the vector. */
static struct ann_change *
apply_borrowed(struct ann_backend *backend, uint64_t label,
	       const struct ann_memory *memory, const unsigned char *packed,
	       unsigned *released, struct ann_search_control *control = nullptr)
{
	struct ann_vector *vector = ann_vector_borrow(
		memory, packed, 2, released, release_borrowed);
	fail_unless(vector != nullptr);
	struct ann_change *change;
	fail_unless(ann_usearch_ops.prepare_shared(backend, label, vector,
						   &change) == ANN_OK);
	ann_vector_unref(vector);
	fail_unless(ann_usearch_ops.apply(change, control) == ANN_OK);
	return change;
}

static void
test_reuse_borrowed_owner(void)
{
	header();
	plan(8);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner old_owner = {}, new_owner = {}, graphs = {};
	struct ann_memory old_memory = owner_memory(&old_owner);
	struct ann_memory new_memory = owner_memory(&new_owner);
	struct ann_memory graph_memory = owner_memory(&graphs);
	unsigned old_released = 0, new_released = 0;
	unsigned char a[] = {0, 0, 128, 63, 0, 0, 0, 64};
	unsigned char b[] = {0, 0, 64, 64, 0, 0, 128, 64};
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend;
	fail_unless(ops->create(&config, &graph_memory, &backend) == ANN_OK);
	ops->finish(apply_borrowed(backend, 1, &old_memory, a, &old_released));
	fail_unless(reclaim_label(backend, 1));
	struct late_stop stop = {};
	struct ann_search_control control = {};
	control.work_limit = UINT64_MAX;
	control.should_stop = stop_at_poll;
	control.ctx = &stop;
	struct ann_change *change = apply_borrowed(backend, 2, &new_memory,
						   b, &new_released, &control);
	ok(old_released == 0 && new_released == 0,
	   "replacing a borrowed vector pins both owners until resolution");
	size_t calls = graphs.calls;
	ops->rollback(change);
	ops->finish(change);
	ok(old_released == 0 && new_released == 1 && graphs.calls == calls &&
	   new_owner.bytes == 0,
	   "rollback releases the new owner and retains the old one");
	stop.stop_at = stop.count;
	stop.count = 0;
	control.work_done = 0;
	float replacement[] = {3, 4};
	fail_unless(prepare_insert(ops, backend, 2, replacement, 2,
				   &change) == ANN_OK);
	is(ops->apply(change, &control), ANN_STOPPED,
	   "cancel at the last poll of slot replacement");
	ops->finish(change);
	uint64_t size;
	ok(old_released == 0 && ops->reclaimable(backend, &size) == 1 &&
	   size == 1 && !ops->contains(backend, 2),
	   "cancelled publication preserves the old owner and the free slot");
	change = apply_borrowed(backend, 2, &new_memory, b, &new_released);
	ops->finish(change);
	ok(old_released == 1 && old_owner.bytes == 0 && new_released == 1,
	   "committing replacement releases only the old owner");
	fail_unless(reclaim_label(backend, 2));
	float vector[] = {5, 6};
	fail_unless(prepare_insert(ops, backend, 3, vector, 2,
				   &change) == ANN_OK);
	fail_unless(ops->apply(change, nullptr) == ANN_OK);
	is(new_released, 1, "pending replacement retains the second owner");
	ops->destroy(backend);
	ok(old_released == 1 && new_released == 2 && new_owner.bytes == 0,
	   "destroying the pending change releases the remaining owner");
	ok(graphs.bytes == 0 && graphs.bad_free == 0 &&
	   old_owner.bad_free == 0 && new_owner.bad_free == 0,
	   "all three allocators receive their own storage");
	check_plan();
	footer();
}

/** Pause the first predicate call until the writer retires the source. */
struct snapshot_reader {
	/** Root pinned by the writer until the reader has joined. */
	struct ann_backend *view;
	/** Protects the handoff between the reader and writer. */
	pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
	/** Signals entry into the search and completion of the write. */
	pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
	/** The reader has entered the visibility filter. */
	bool entered = false;
	/** The writer has finished its changes and the reader may proceed. */
	bool resume = false;
	/** Search result read by the writer after joining. */
	bool success = false;
};

static bool
wait_for_writer(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	auto *reader = static_cast<struct snapshot_reader *>(ctx);
	if (!reader->entered) {
		fail_unless(pthread_mutex_lock(&reader->mutex) == 0);
		reader->entered = true;
		fail_unless(pthread_cond_signal(&reader->cond) == 0);
		while (!reader->resume)
			fail_unless(pthread_cond_wait(&reader->cond,
						      &reader->mutex) == 0);
		fail_unless(pthread_mutex_unlock(&reader->mutex) == 0);
	}
	return accept_odd_label(label, vector, nullptr);
}

static bool
snapshot_finds(struct ann_backend *view, float coordinate, uint64_t label,
	       const struct ann_filter *filter)
{
	struct owner scratch = {};
	struct ann_memory memory = owner_memory(&scratch);
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 1;
	opts.query_dimension = 2;
	opts.control = &control;
	opts.filter = filter;
	opts.memory = &memory;
	float query[] = {coordinate, 0};
	struct ann_candidate found;
	uint32_t count;
	enum ann_status rc = ann_usearch_ops.search(view, query, &opts, &found,
						   &count);
	if (rc != ANN_OK || count != 1)
		return false;
	bool matches = found.label == label && found.distance == 0;
	return matches && scratch.calls > 0 && scratch.bytes == 0 &&
	       scratch.bad_free == 0;
}

static void *
snapshot_reader_f(void *opaque)
{
	auto *reader = static_cast<struct snapshot_reader *>(opaque);
	struct ann_filter filter = {wait_for_writer, reader};
	reader->success = snapshot_finds(reader->view, 0, 1, &filter);
	/* A search failure before admission must not strand the writer. */
	fail_unless(reader->entered);
	return nullptr;
}

static void
test_concurrent_snapshot(void)
{
	header();
	plan(5);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {}, views = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_memory view_memory = owner_memory(&views);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *backend, *view;
	fail_unless(ops->create(&config, &memory, &backend) == ANN_OK);
	fail_unless(ops->snapshot(backend, &view_memory, &view) == ANN_OK);
	size_t empty_bytes = views.bytes;
	ops->destroy(view);
	for (uint64_t label = 1; label <= 64; ++label) {
		float vector[] = {(float)(label - 1), 0};
		fail_unless(insert(ops, backend, label, vector) == ANN_OK);
	}
	size_t calls = owner.calls;
	fail_unless(ops->snapshot(backend, &view_memory, &view) == ANN_OK);
	ok(owner.calls == calls && views.bytes == empty_bytes,
	   "pinning a multi-page graph costs as much as an empty root");
	struct ann_backend *sibling;
	fail_unless(ops->snapshot(backend, &view_memory, &sibling) == ANN_OK);
	struct snapshot_reader reader = {view};
	pthread_t thread;
	fail_unless(pthread_create(&thread, nullptr, snapshot_reader_f,
				   &reader) == 0);
	fail_unless(pthread_mutex_lock(&reader.mutex) == 0);
	while (!reader.entered)
		fail_unless(pthread_cond_wait(&reader.cond,
					      &reader.mutex) == 0);

	fail_unless(reclaim_label(backend, 1));
	float replacement[] = {1000, 0};
	fail_unless(insert(ops, backend, 65, replacement) == ANN_OK);
	struct ann_candidate found[2];
	uint32_t count;
	ok(search(ops, backend, replacement, found, &count) == ANN_OK &&
	   count == 2 && found[0].label == 65 && found[0].distance == 0,
	   "the writer sees the replacement while the reader holds its root");
	ops->destroy(backend);
	struct ann_filter filter = {accept_odd_label, nullptr};
	ok(snapshot_finds(view, 62, 63, &filter),
	   "a second search uses private scratch on the same pinned root");
	reader.resume = true;
	fail_unless(pthread_cond_signal(&reader.cond) == 0);
	fail_unless(pthread_mutex_unlock(&reader.mutex) == 0);
	/* Release a shared root while the first search finishes using it. */
	ops->destroy(sibling);
	fail_unless(pthread_join(thread, nullptr) == 0);
	ok(reader.success, "the paused search finishes with its original row");
	fail_unless(pthread_cond_destroy(&reader.cond) == 0);
	fail_unless(pthread_mutex_destroy(&reader.mutex) == 0);
	ops->destroy(view);
	ok(owner.bytes == 0 && views.bytes == 0 && owner.bad_free == 0 &&
	   views.bad_free == 0, "the last reader releases both owners");
	check_plan();
	footer();
}

static bool
match_snapshot_label(uint64_t label, const struct ann_vector *, void *ctx)
{
	return label == *static_cast<const uint64_t *>(ctx);
}

/** A missing expected vector means that this label was reclaimed. */
static void
check_snapshot_version(struct ann_backend *view, uint64_t label,
		       const float *expected, const char *message)
{
	struct ann_filter filter = {match_snapshot_label, &label};
	struct ann_search_control control = {};
	control.work_limit = 100000;
	struct ann_search_opts opts = {};
	opts.candidate_limit = 2;
	opts.query_dimension = 2;
	opts.filter = &filter;
	opts.control = &control;
	float zero[] = {0, 0};
	struct ann_candidate found[2];
	uint32_t count = 0;
	auto rc = ann_usearch_ops.search(view, expected != nullptr ?
					 expected : zero, &opts, found, &count);
	uint32_t wanted = expected != nullptr ? 1 : 0;
	bool matches = rc == ANN_OK && count == wanted;
	if (matches && count != 0)
		matches = found[0].label == label && found[0].distance == 0;
	ok(matches, "%s (status %d, count %u)", message, (int)rc, count);
}

/** GC affects only snapshots captured after it releases a version. */
static void
test_snapshot_reclaim(void)
{
	header();
	plan(9);
	const struct ann_backend_ops *ops = &ann_usearch_ops;
	struct owner owner = {};
	struct ann_memory memory = owner_memory(&owner);
	struct ann_config config = {2, ANN_L2, nullptr};
	struct ann_backend *graph;
	fail_unless(ops->create(&config, &memory, &graph) == ANN_OK);
	float old[] = {1, 0}, other[] = {4, 0}, next[] = {8, 0};
	fail_unless(insert(ops, graph, 11, old) == ANN_OK);
	fail_unless(insert(ops, graph, 22, other) == ANN_OK);
	fail_unless(ops->set_live(graph, 11, false) == ANN_OK);
	struct ann_backend *retired, *reclaimed, *applied, *undone, *reused;
	fail_unless(ops->snapshot(graph, &memory, &retired) == ANN_OK);
	fail_unless(ops->reclaim(graph, 11) == ANN_OK);
	fail_unless(ops->snapshot(graph, &memory, &reclaimed) == ANN_OK);
	struct ann_change *change;
	fail_unless(prepare_insert(ops, graph, 11, next, 2, &change) ==
		    ANN_OK);
	fail_unless(ops->apply(change, nullptr) == ANN_OK);
	fail_unless(ops->snapshot(graph, &memory, &applied) == ANN_OK);
	ops->rollback(change);
	ops->finish(change);
	fail_unless(ops->snapshot(graph, &memory, &undone) == ANN_OK);

	/* Reuse the other slot while the old label still routes the graph. */
	fail_unless(reclaim_label(graph, 22));
	fail_unless(insert(ops, graph, 11, next) == ANN_OK);
	fail_unless(ops->snapshot(graph, &memory, &reused) == ANN_OK);

	struct ann_backend *outer, *committed;
	fail_unless(prepare_insert(ops, graph, 33, old, 2, &change) ==
		    ANN_OK);
	fail_unless(ops->apply(change, nullptr) == ANN_OK);
	fail_unless(ops->snapshot(graph, &memory, &outer) == ANN_OK);
	fail_unless(insert(ops, graph, 44, other) == ANN_OK);
	ops->rollback(change);
	ops->finish(change);
	fail_unless(ops->snapshot(graph, &memory, &committed) == ANN_OK);
	ops->destroy(graph);

	check_snapshot_version(retired, 11, old, "filter admits retired label");
	check_snapshot_version(reclaimed, 11, nullptr,
			       "reclaimed label is absent at capture");
	check_snapshot_version(applied, 11, next, "pin retains applied row");
	check_snapshot_version(undone, 11, nullptr,
			       "undo restores an already reclaimed version");
	check_snapshot_version(reused, 11, next,
			       "only one physical version has the reused label");
	check_snapshot_version(outer, 33, old, "pin precedes outer rollback");
	check_snapshot_version(committed, 33, nullptr,
			       "mixed rollback leaves only a routing slot");
	check_snapshot_version(committed, 44, other, "inner insert survives");
	struct ann_backend *views[] = {retired, reclaimed, applied, undone,
				       reused, outer, committed};
	for (auto *view : views)
		ops->destroy(view);
	ok(owner.bytes == 0 && owner.bad_free == 0, "release all roots");
	check_plan();
	footer();
}

int
main(void)
{
	plan(31);
	test_validation();
	test_lookup_collisions();
	test_destroy_pending();
	test_nested_updates();
	test_grow_with_reclaimed_slots();
	test_lifecycle(ann_backend_find("flat"));
	test_lifecycle(&ann_usearch_ops);
	test_filtered_topk(ann_backend_find("flat"));
	test_filtered_topk(&ann_usearch_ops);
	test_ranked_topk();
	test_exhaustive_ordered_search();
	test_failed_insert();
	test_search_validation();
	test_interrupted_search(false);
	test_interrupted_search(true);
	test_failed_search();
	test_interrupted_insert();
	test_late_cancel();
	test_rollback_no_alloc();
	test_growth_and_retire();
	test_shared_memtx_quota();
	test_quota_exhaustion();
	test_shared_coordinates();
	test_borrowed_coordinates(ANN_L2);
	test_borrowed_coordinates(ANN_COSINE);
	test_slot_reuse();
	test_reuse_failures(true);
	test_reuse_failures(false);
	test_reuse_borrowed_owner();
	test_snapshot_reclaim();
	test_concurrent_snapshot();
	return check_plan();
}
