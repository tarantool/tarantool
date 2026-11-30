/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

struct index;
struct index_def;
struct memtx_engine;
struct port;
struct index_read_view;
struct index_read_view_iterator;

/** Options for a live VECTOR index search. */
struct memtx_vector_search_opts {
	/** Start of the MsgPack key. */
	const char *key;
	/** End of the MsgPack key. */
	const char *key_end;
	/** Optional MsgPack array of unsigned filter values. */
	const char *filter;
	/** End of the filter array, when supplied. */
	const char *filter_end;
	/** Maximum number of tuples to return. */
	uint32_t limit;
	/** Search width override, or zero to use the index default. */
	uint32_t ef_search;
	/** One-based filter field, or zero without a filter. */
	uint32_t filter_fieldno;
	/** Whether select() requested an offset or an iterator position. */
	bool pagination;
	/** Requested time budget in seconds. */
	double timeout;
};

/** Server resource policy, independent of any particular embedding model. */
enum { MEMTX_VECTOR_MAX_DIMENSION = 4096 };

/** Create one empty secondary index for an embedding field. */
struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def);

/** Select and prepare a bounded batch of neighbor tuples. */
int
memtx_vector_index_select(struct index *index, const char *key,
			  const struct memtx_vector_search_opts *opts,
			  struct port *port, double *distances);

/** Materialize a bounded NEIGHBOR result from a read-view HNSW snapshot. */
int
memtx_vector_read_view_select(struct index_read_view *view,
			      const char *key, uint32_t limit, bool pagination,
			      struct index_read_view_iterator *it);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
