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
struct rlist;
struct tuple;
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
	/** Requested time budget in seconds. */
	double timeout;
};

/** Server resource policy, independent of any particular embedding model. */
enum { MEMTX_VECTOR_MAX_DIMENSION = 4096 };

/** Create one empty secondary index for an embedding field. */
struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def);

/** Retire a binding after memtx releases its dependent readers. */
void
memtx_vector_index_gc_tuple(struct index *index, struct tuple *tuple);

/** Release a detached version if physical rollback left it unbound. */
void
memtx_vector_index_gc_retired_tuple(struct index *index, struct tuple *tuple);

/** Finish a statement or undo its graph and binding changes. */
void
memtx_vector_index_replace_finish(struct index *index, struct rlist *results,
				  bool rollback);

/** Replace the graph and tuple-label generation after a successful replay. */
int
memtx_vector_index_rebuild(struct index *index);

/** Select and prepare a bounded batch of neighbor tuples. */
int
memtx_vector_index_select(struct index *index, const char *key,
			  const struct memtx_vector_search_opts *opts,
			  struct port *port, double *distances);

/** Materialize a bounded NEIGHBOR result from a read-view HNSW snapshot. */
int
memtx_vector_read_view_select(struct index_read_view *view,
			      const char *key, uint32_t part_count,
			      uint32_t limit,
			      struct index_read_view_iterator *it);

/** Use the frozen primary index for tuple lookups, creating it if needed. */
int
memtx_vector_read_view_set_primary(struct index_read_view *view,
				   struct index *primary);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
