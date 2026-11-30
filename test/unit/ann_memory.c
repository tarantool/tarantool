/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "box/ann_memory.h"
#include "errinj.h"
#include "fiber.h"
#include "memory.h"
#include "trivia/util.h"

#include <stdint.h>

#define UNIT_TAP_COMPATIBLE 1
#include "unit.h"
#include "ann_test_utils.h"

static void
test_shared_quota(void)
{
	header();
	plan(14);
	struct quota quota;
	quota_init(&quota, 4096);
	struct ann_quota_memory first, second;
	ann_quota_memory_create(&first, &quota);
	ann_quota_memory_create(&second, &quota);
	struct ann_memory a = ann_quota_memory_bind(&first);
	struct ann_memory b = ann_quota_memory_bind(&second);
	void *p = a.alloc(a.ctx, 1);
	void *q = b.alloc(b.ctx, QUOTA_UNIT_SIZE);
	ok(p != NULL && q != NULL, "two owners allocate from one quota");
	ok((uintptr_t)p % _Alignof(max_align_t) == 0,
	   "allocation has maximal C alignment");
	is(quota_used(&quota), 2048, "each allocation occupies one unit");
	is(first.bytes, 1, "owner counts the requested bytes");
	is(second.bytes, QUOTA_UNIT_SIZE, "exact unit needs no padding");
	is(first.blocks, 1, "first owner retains one block");
	is(second.blocks, 1, "second owner retains one block");
	void *large = a.alloc(a.ctx, 3000);
	is(large, NULL, "shared quota rejects an oversized allocation");
	is(quota_used(&quota), 2048, "failure has no quota side effect");
	a.free(a.ctx, p, 1);
	is(first.charged, 0, "first owner releases its charge");
	is(quota_used(&quota), 1024, "second owner retains its charge");
	b.free(b.ctx, q, QUOTA_UNIT_SIZE);
	is(second.charged, 0, "second owner releases its charge");
	is(quota_used(&quota), 0, "shared quota returns to zero");
	ok(first.bytes == 0 && second.bytes == 0, "owners release all bytes");
	check_plan();
	footer();
}

static void
test_two_generations(void)
{
	header();
	plan(9);
	struct quota quota;
	quota_init(&quota, 16384);
	struct ann_quota_memory older, newer;
	ann_quota_memory_create(&older, &quota);
	ann_quota_memory_create(&newer, &quota);
	struct ann_memory old_memory = ann_quota_memory_bind(&older);
	struct ann_memory new_memory = ann_quota_memory_bind(&newer);
	struct ann_config config = {2, ANN_L2, NULL};
	const struct ann_backend_ops *ops = ann_backend_find("flat");
	struct ann_backend *old_backend = NULL, *new_backend = NULL;
	is(ops->create(&config, &old_memory, &old_backend), ANN_OK,
	   "old generation creates");
	is(ops->create(&config, &new_memory, &new_backend), ANN_OK,
	   "new generation creates under the same quota");
	size_t header_bytes = newer.bytes;
	float data[] = {1, 2};
	struct ann_vector *vector = test_vector_new(&old_memory, data, 2);
	fail_unless(vector != NULL);
	struct ann_backend *generations[] = {old_backend, new_backend};
	struct ann_change *changes[lengthof(generations)];
	for (size_t i = 0; i < lengthof(generations); ++i) {
		is(ops->prepare_shared(generations[i], 1, vector, &changes[i]),
		   ANN_OK, "generation %zu retains the shared vector", i);
		fail_unless(ops->apply(changes[i], NULL) == ANN_OK);
	}
	ann_vector_unref(vector);
	ops->finish(changes[1]);
	ops->rollback(changes[0]);
	ops->finish(changes[0]);
	ok(!ops->contains(old_backend, 1), "old generation rolls back");
	ops->destroy(old_backend);
	ok(older.blocks == 1 && older.charged == QUOTA_UNIT_SIZE &&
	   older.bytes == sizeof(struct test_vector) + sizeof(data) &&
	   quota_used(&quota) == older.charged + newer.charged,
	   "the shared vector remains charged to its original owner");
	struct ann_backend_stats stats;
	ops->stat(new_backend, &stats);
	ok(stats.live == 1 && newer.bytes == header_bytes + stats.lookup_bytes,
	   "new generation retains the entry without charging for coordinates");
	ops->destroy(new_backend);
	ok(older.blocks == 0 && newer.blocks == 0 &&
	   older.bytes == 0 && newer.bytes == 0,
	   "both generation owners release all blocks and bytes");
	is(quota_used(&quota), 0, "shared quota is empty at final destroy");
	check_plan();
	footer();
}

static void
test_maintenance_reserve(void)
{
	header();
	plan(17);
	struct quota quota;
	quota_init(&quota, 4096);
	struct ann_quota_memory owner, writer;
	ann_quota_memory_create(&owner, &quota);
	ann_quota_memory_create(&writer, &quota);
	struct ann_memory memory = ann_quota_memory_bind(&owner);
	struct ann_memory other = ann_quota_memory_bind(&writer);
	ok(ann_quota_memory_reserve(&owner, 2049), "reserve maintenance quota");
	is(quota_used(&quota), 3072, "reservation rounds up to whole units");
	void *p = other.alloc(other.ctx, 1);
	ok(p != NULL, "writer consumes only unreserved quota");
	is(other.alloc(other.ctx, 1), NULL, "writer cannot consume reserve");
	ok(!ann_quota_memory_reserve(&owner, 4096) && owner.reserved == 3072,
	   "failed growth keeps the existing reservation");
	owner.use_reserve = true;
	is(memory.alloc(memory.ctx, 3073), NULL,
	   "maintenance cannot exceed its reservation");
	void *q = memory.alloc(memory.ctx, 2000);
	ok(q != NULL, "maintenance proceeds with a full shared quota");
	is(owner.reserved, 1024, "allocation transfers reserved charge");
	is(quota_used(&quota), 4096, "transfer does not double charge");
	memory.free(memory.ctx, q, 2000);
	is(owner.reserved, 3072, "maintenance free replenishes the reserve");
	q = memory.alloc(memory.ctx, 2000);
	fail_unless(q != NULL);
	owner.use_reserve = false;
	memory.free(memory.ctx, q, 2000);
	is(owner.reserved, 1024, "normal free preserves the unused reserve");
	is(quota_used(&quota), 2048, "normal free returns quota to writers");
	ok(ann_quota_memory_reserve(&owner, 0), "unused reserve releases");
	is(quota_used(&quota), 1024, "writer allocation survives cleanup");
	writer.use_reserve = true;
	other.free(other.ctx, p, 1);
	is(writer.reserved, 1024, "maintenance retains the normal allocation");
	ok(ann_quota_memory_reserve(&writer, 0), "release the retained charge");
	is(quota_used(&quota), 0, "all allocations and reserve released");
	check_plan();
	footer();
}

static void
test_quota_limits(void)
{
	header();
	plan(9);
	struct quota quota;
	quota_init(&quota, QUOTA_MAX);
	struct ann_quota_memory owner;
	ann_quota_memory_create(&owner, &quota);
	struct ann_memory memory = ann_quota_memory_bind(&owner);
	is(memory.alloc(memory.ctx, 0), NULL, "zero-size allocation");
	is(memory.alloc(memory.ctx, SIZE_MAX), NULL,
	   "allocation size exceeds the quota representation");
	memory.free(memory.ctx, NULL, 0);
	ok(!ann_quota_memory_reserve(&owner, QUOTA_MAX),
	   "reject a single reservation too large for quota_release");
	size_t limit = QUOTA_MAX - QUOTA_UNIT_SIZE;
	void *p = memory.alloc(memory.ctx, 1);
	fail_unless(p != NULL);
	ok(ann_quota_memory_reserve(&owner, limit),
	   "reserve the remaining quota");
	is(owner.reserved, limit, "reservation holds the requested units");
	owner.use_reserve = true;
	memory.free(memory.ctx, p, 1);
	is(owner.reserved, QUOTA_MAX, "a free replenishes the full reserve");
	is(quota_used(&quota), QUOTA_MAX, "a transfer keeps the charge");
	ok(ann_quota_memory_reserve(&owner, 0), "release accumulated quota");
	is(quota_used(&quota), 0, "all units return to the shared quota");
	check_plan();
	footer();
}

#ifndef NDEBUG
static void
test_alloc_failure(void)
{
	header();
	plan(5);
	struct quota quota;
	quota_init(&quota, 4096);
	struct ann_quota_memory owner;
	ann_quota_memory_create(&owner, &quota);
	struct ann_memory memory = ann_quota_memory_bind(&owner);
	struct errinj *inj = errinj(ERRINJ_VECTOR_ALLOC, ERRINJ_INT);
	inj->iparam = 1;
	void *p = memory.alloc(memory.ctx, 1);
	fail_unless(p != NULL);
	is(memory.alloc(memory.ctx, 1025), NULL, "injected allocation fails");
	is(quota_used(&quota), 1024, "failed allocation returns its charge");
	fail_unless(ann_quota_memory_reserve(&owner, 2048));
	owner.use_reserve = true;
	inj->iparam = 0;
	is(memory.alloc(memory.ctx, 1025), NULL, "reserved allocation fails");
	ok(owner.reserved == 2048 && quota_used(&quota) == 3072,
	   "failed allocation restores the reserve");
	ok(owner.bytes == 1 && owner.blocks == 1 && owner.charged == 1024,
	   "only the original allocation is counted");
	owner.use_reserve = false;
	memory.free(memory.ctx, p, 1);
	fail_unless(ann_quota_memory_reserve(&owner, 0));
	check_plan();
	footer();
}
#endif

static void
alloc_and_free(struct ann_memory *memory)
{
	void *p = memory->alloc(memory->ctx, 1);
	fail_unless(p != NULL);
	memory->free(memory->ctx, p, 1);
}

static int
writer_f(va_list ap)
{
	struct ann_memory *memory = va_arg(ap, struct ann_memory *);
	uint64_t csw = fiber_csw(NULL);
	alloc_and_free(memory);
	is(fiber_csw(NULL), csw, "another fiber can free without yielding");
	return 0;
}

static int
gc_f(va_list ap)
{
	(void)ap;
	struct quota quota;
	quota_init(&quota, 1024);
	struct ann_quota_memory owner;
	ann_quota_memory_create(&owner, &quota);
	struct ann_memory memory = ann_quota_memory_bind(&owner);
	uint64_t csw = fiber_csw(NULL);
	alloc_and_free(&memory);
	is(fiber_csw(NULL), csw, "ordinary cleanup does not yield");
	ann_quota_memory_start_gc(&owner);
	ok(owner.gc_deadline > 0, "start GC sets a deadline");
	owner.gc_deadline = INT64_MAX;
	alloc_and_free(&memory);
	is(fiber_csw(NULL), csw, "free within the time slice does not yield");
	owner.gc_deadline = 1;
	struct fiber *writer = fiber_new("writer", writer_f);
	fiber_set_joinable(writer, true);
	fiber_start(writer, &memory);
	fail_unless(fiber_join(writer) == 0);

	csw = fiber_csw(NULL);
	fiber_cancel(fiber());
	alloc_and_free(&memory);
	ok(fiber_csw(NULL) > csw, "expired cleanup yields on free");
	ok(owner.gc_deadline > 1 && quota_used(&quota) == 0,
	   "cancelled cleanup completes and renews its deadline");
	owner.gc_deadline = 1;
	ann_quota_memory_stop_gc(&owner);
	csw = fiber_csw(NULL);
	alloc_and_free(&memory);
	is(fiber_csw(NULL), csw, "free after GC does not yield");
	ev_break(loop(), EVBREAK_ALL);
	return 0;
}

static void
test_gc(void)
{
	header();
	plan(7);
	memory_init();
	fiber_init(fiber_c_invoke);
	fiber_wakeup(fiber_new("gc", gc_f));
	ev_run(loop(), 0);
	fiber_free();
	memory_free();
	check_plan();
	footer();
}

int
main(void)
{
#ifdef NDEBUG
	plan(5);
#else
	plan(6);
#endif
	test_shared_quota();
	test_two_generations();
	test_maintenance_reserve();
	test_quota_limits();
#ifndef NDEBUG
	test_alloc_failure();
#endif
	test_gc();
	return check_plan();
}
