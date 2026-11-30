/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

struct index;
struct index_def;
struct memtx_engine;
struct port;
struct space_read_view_handle;

/** Options for a VECTOR index search. */
struct memtx_vector_search_opts {
	/** Search key encoded as a MsgPack array. */
	const char *key;
	/** Optional MsgPack array of unsigned filter values. */
	const char *filter;
	/** Name of the unsigned field to filter on, or NULL. */
	const char *filter_field;
	/** Length of the field name in bytes. */
	size_t filter_field_len;
	/** Maximum number of tuples to return. */
	uint32_t limit;
	/** Search width override, or zero to use the index default. */
	uint32_t ef_search;
	/** Requested time budget in seconds. */
	double timeout;
};

/** Server resource policy, independent of any particular embedding model. */
enum { MEMTX_VECTOR_MAX_DIMENSION = 4096 };

/** Create one empty secondary index for an embedding field. */
struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def);

/** Append visible neighbors and optionally their distances. */
int
memtx_vector_search(uint32_t space_id, uint32_t index_id,
		    const struct memtx_vector_search_opts *opts,
		    struct port *port, double *distances);

/** Search a frozen graph and resolve the results in its primary index. */
int
memtx_vector_read_view_search(struct space_read_view_handle *space,
			      uint32_t index_id,
			      const struct memtx_vector_search_opts *opts,
			      struct port *port, double *distances);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
