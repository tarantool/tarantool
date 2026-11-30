/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

/** Status returned across the backend boundary. */
enum ann_status {
	ANN_OK,
	ANN_INVALID,
	ANN_OUT_OF_MEMORY,
	ANN_NOT_FOUND,
	ANN_EXISTS,
	ANN_TIMEOUT,
	ANN_WORK_LIMIT,
	ANN_STOPPED,
	ANN_BUSY,
};

/** Minimized distance function. */
enum ann_metric {
	ANN_L2,
	ANN_COSINE,
	ANN_IP,
};

/** Shared control state across all rounds of one search. */
struct ann_search_control {
	/** Absolute monotonic deadline, or zero when absent. */
	uint64_t deadline_ns;
	/** Maximum number of component or candidate visits; positive. */
	uint64_t work_limit;
	/** Visits consumed by this operation so far. */
	uint64_t work_done;
	/** Current monotonic time; required when deadline_ns is set. */
	uint64_t (*now_ns)(void *ctx);
	/** Optional caller stop check that never yields. */
	bool (*should_stop)(void *ctx);
	/** Caller state shared by both callbacks. */
	void *ctx;
};

/** Check the deadline and cancellation, then charge one unit of work. */
enum ann_status
ann_search_control_step(struct ann_search_control *control);

/** Check the deadline and cancellation without requiring more work. */
enum ann_status
ann_search_control_poll(struct ann_search_control *control);

#if defined(__cplusplus)
} /* extern "C" */
#endif
