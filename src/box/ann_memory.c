/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_memory.h"
#include "clock.h"
#include "errinj.h"
#include "fiber.h"
#include "trivia/util.h"

#include <assert.h>
#include <stdlib.h>

/** Time slice for frees during generation cleanup, in nanoseconds. */
static const int64_t ann_gc_slice_ns = 1000000;

/** Return a charge to the pool selected for the current operation. */
static void
ann_quota_refund(struct ann_quota_memory *owner, size_t charge)
{
	if (owner->use_reserve)
		owner->reserved += charge;
	else
		quota_release(owner->quota, charge);
}

/** Debit the quota before allocating and refund it on failure. */
static void *
ann_quota_alloc(void *ctx, size_t size)
{
	struct ann_quota_memory *owner = ctx;
	if (size == 0 || size > QUOTA_MAX - QUOTA_UNIT_SIZE)
		return NULL;
	size_t charge = ROUND_UP_TO_POWER_OF_2(size, QUOTA_UNIT_SIZE);
	if (owner->use_reserve) {
		if (charge > owner->reserved)
			return NULL;
		owner->reserved -= charge;
	} else if (quota_use(owner->quota, charge) == -1) {
		return NULL;
	}
	ERROR_INJECT_COUNTDOWN(ERRINJ_VECTOR_ALLOC, goto fail);
	void *ptr;
	if (posix_memalign(&ptr, _Alignof(max_align_t), size) != 0)
		goto fail;
	owner->bytes += size;
	owner->charged += charge;
	owner->blocks++;
	return ptr;
fail:
	ann_quota_refund(owner, charge);
	return NULL;
}

static void
ann_quota_free(void *ctx, void *ptr, size_t size)
{
	if (ptr == NULL)
		return;
	struct ann_quota_memory *owner = ctx;
	size_t charge = ROUND_UP_TO_POWER_OF_2(size, QUOTA_UNIT_SIZE);
	assert(owner->bytes >= size && owner->charged >= charge &&
	       owner->blocks > 0);
	owner->bytes -= size;
	owner->charged -= charge;
	owner->blocks--;
	free(ptr);
	ann_quota_refund(owner, charge);
	if (owner->gc_fiber != NULL && owner->gc_fiber == fiber() &&
	    clock_monotonic64() >= owner->gc_deadline) {
		/* A cancelled fiber must still finish cleanup. */
		fiber_sleep(0);
		owner->gc_deadline = clock_monotonic64() + ann_gc_slice_ns;
	}
}

void
ann_quota_memory_start_gc(struct ann_quota_memory *owner)
{
	assert(owner->gc_fiber == NULL);
	owner->gc_fiber = fiber();
	owner->gc_deadline = clock_monotonic64() + ann_gc_slice_ns;
}

void
ann_quota_memory_stop_gc(struct ann_quota_memory *owner)
{
	assert(owner->gc_fiber == fiber());
	owner->gc_fiber = NULL;
}

bool
ann_quota_memory_reserve(struct ann_quota_memory *owner, size_t bytes)
{
	if (bytes > QUOTA_MAX - QUOTA_UNIT_SIZE)
		return false;
	bytes = ROUND_UP_TO_POWER_OF_2(bytes, QUOTA_UNIT_SIZE);
	if (bytes > owner->reserved) {
		if (quota_use(owner->quota, bytes - owner->reserved) == -1)
			return false;
	} else if (bytes < owner->reserved) {
		size_t refund = owner->reserved - bytes;
		/* Frees can refill the reserve up to the entire quota. */
		if (refund == QUOTA_MAX) {
			quota_release(owner->quota, QUOTA_UNIT_SIZE);
			refund -= QUOTA_UNIT_SIZE;
		}
		quota_release(owner->quota, refund);
	}
	owner->reserved = bytes;
	return true;
}

void
ann_quota_memory_create(struct ann_quota_memory *owner, struct quota *quota)
{
	assert(quota != NULL);
	*owner = (struct ann_quota_memory){.quota = quota};
}

/** Charge allocations and return freed quota through the same owner. */
struct ann_memory
ann_quota_memory_bind(struct ann_quota_memory *owner)
{
	struct ann_memory result = {
		.ctx = owner,
		.alloc = ann_quota_alloc,
		.free = ann_quota_free,
	};
	return result;
}
