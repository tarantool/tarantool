/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

struct index;
struct index_def;
struct memtx_engine;
struct port;

/** Options for a VECTOR index search. */
struct memtx_vector_search_opts {
	/** Search key encoded as a MsgPack array. */
	const char *key;
	/** Maximum number of tuples to return. */
	uint32_t limit;
};

/** Server resource policy, independent of any particular embedding model. */
enum { MEMTX_VECTOR_MAX_DIMENSION = 4096 };

/** Create one empty secondary index for an embedding field. */
struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def);

/** Append visible neighbors. */
int
memtx_vector_search(uint32_t space_id, uint32_t index_id,
		    const struct memtx_vector_search_opts *opts,
		    struct port *port);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
