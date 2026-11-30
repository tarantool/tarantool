/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "lib/ann/ann_backend.h"

#include <small/quota.h>

#if defined(__cplusplus)
extern "C" {
#endif

struct fiber;

/** Quota owner shared by all allocations of one ANN generation. */
struct ann_quota_memory {
	/** Shared memtx quota. */
	struct quota *quota;
	/** Requested bytes in outstanding allocations. */
	size_t bytes;
	/** Bytes charged for outstanding allocations after quota rounding. */
	size_t charged;
	/** Number of outstanding blocks. */
	size_t blocks;
	/** Quota held for future maintenance allocations. */
	size_t reserved;
	/**
	 * Charge allocations to the reserve and refund frees to it while
	 * performing maintenance. Switching modes affects future frees of
	 * existing blocks as well as new allocations.
	 */
	bool use_reserve;
	/** Only this fiber may yield during a free. */
	struct fiber *gc_fiber;
	/** Next GC yield deadline in monotonic nanoseconds. */
	int64_t gc_deadline;
};

/** Initialize a memory owner against the engine's shared quota. */
void
ann_quota_memory_create(struct ann_quota_memory *owner,
			struct quota *quota);

/** Change the amount of unused quota reserved for maintenance. */
bool
ann_quota_memory_reserve(struct ann_quota_memory *owner, size_t bytes);

/** Return backend allocation callbacks bound to this owner. */
struct ann_memory
ann_quota_memory_bind(struct ann_quota_memory *owner);

/** Allow frees by the current fiber to yield during generation cleanup. */
void
ann_quota_memory_start_gc(struct ann_quota_memory *owner);

/** End yielding cleanup before a surviving owner outlives the GC fiber. */
void
ann_quota_memory_stop_gc(struct ann_quota_memory *owner);

#if defined(__cplusplus)
} /* extern "C" */
#endif
