/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "memtx_vector.h"

#include <cmath>

#include "ann_memory.h"
#include "ann_tuple_map.h"
#include "box.h"
#include "clock.h"
#include "errinj.h"
#include "error.h"
#include "fiber.h"
#include "index.h"
#include "info/info.h"
#include "lib/ann/ann_backend.h"
#include "lib/ann/ann_hnsw.h"
#include "lib/ann/ann_numeric.h"
#include "lib/ann/ann_vector.h"
#include "memtx_engine.h"
#include "memtx_index.h"
#include "memtx_tx.h"
#include "mp_embedding.h"
#include "mp_extension_types.h"
#include "port.h"
#include "read_view.h"
#include "small/region.h"
#include "space.h"
#include "space_cache.h"
#include "trivia/util.h"
#include "tuple.h"
#include "txn.h"

/** Incremental VECTOR counters reset by box.stat.reset(). */
struct memtx_vector_stat {
	/** Completed maintenance passes. */
	uint64_t rebuilds;
	/** Failed maintenance passes. */
	uint64_t rebuild_errors;
	/** Cumulative local search requests. */
	uint64_t search_requests;
	/** Cumulative failed local search requests. */
	uint64_t search_errors;
	/** Cumulative request-deadline expirations. */
	uint64_t search_timeouts;
	/** Cumulative time in admitted local searches, including failures. */
	uint64_t search_duration_ns;
	/** Cumulative candidates scored by searches. */
	uint64_t visited_candidates;
	/** Cumulative budget units spent in searches. */
	uint64_t search_work;
	/** Cumulative adjacency lists expanded by searches. */
	uint64_t expanded_nodes;
	/** Cumulative reseedings after the search frontier emptied. */
	uint64_t search_restarts;
	/** Cumulative predicate rejections, including visibility. */
	uint64_t filtered_candidates;
};

/** A memtx secondary index backed by one ANN graph. */
struct memtx_vector_index {
	/** Generic index interface. */
	struct index base;
	/** Number of scalar coordinates in each vector. */
	unsigned dimension;
	/** All generation allocators, including ones pinned by read views. */
	struct rlist generations;
	/** Read-view headers charged separately from shared graph pages. */
	struct ann_quota_memory read_view_memory;
	/** All backend allocations are charged to the memtx quota. */
	struct ann_quota_memory *memory_owner;
	/** Private generation being built or reclaimed, if any. */
	struct ann_quota_memory *transient_memory;
	/** Tuple bindings and embedding groups independent of generations. */
	struct ann_quota_memory common_memory;
	/** Coordinates shared by current and transient generations. */
	struct ann_quota_memory vector_memory;
	/** Unused quota reserved for the next maintenance pass. */
	struct ann_quota_memory maintenance;
	/** Group registry with reusable labels. */
	struct ann_tuple_map groups;
	/** Private graph receiving concurrent DML during rebuild. */
	struct ann_backend *builder;
	/** New groups admitted during this rebuild. */
	uint32_t builder_inserts;
	/** Bound on concurrent graph growth while migrating initial groups. */
	uint32_t builder_insert_limit;
	/** Peak embedding count required by retained tuple versions. */
	uint64_t embedding_peak;
	/** Background maintenance worker holding an index reference. */
	struct fiber *gc_fiber;
	/** Operations selected for both index generations. */
	const struct ann_backend_ops *ops;
	/** Current ANN graph generation. */
	struct ann_backend *backend;
	/** Stable labels and retained tuple addresses. */
	struct ann_tuple_map tuples;
	/** Process-local identifier of the active graph generation. */
	uint64_t generation;
	/** Cumulative search and maintenance counters. */
	struct memtx_vector_stat stat;
	/** Estimated peak temporary bytes allocated by this layer. */
	uint64_t temporary_peak;
};

/** A generation allocator survives rebuild while a snapshot retains it. */
struct vector_generation_memory {
	/** Stable allocator context stored in graph and persistent pages. */
	struct ann_quota_memory base;
	/** Link in the owning index's generation list. */
	struct rlist link;
	/** Current or transient generation and read-view references. */
	uint32_t refs;
};

/** Frozen backend with a storage-lifetime and quota pin. */
struct memtx_vector_snapshot {
	/** Index pin keeps borrowed coordinate allocator contexts alive. */
	struct memtx_vector_index *index;
	/** Allocator of graph pages shared with the source. */
	struct ann_quota_memory *source_memory;
	/** Immutable backend; each search uses its own temporary context. */
	struct ann_backend *backend;
};

static struct ann_quota_memory *
vector_generation_new(struct memtx_vector_index *index, bool use_reserve)
{
	/*
	 * Charge the allocator descriptor to its own generation. Bootstrap
	 * the accounting on the stack until the descriptor is allocated.
	 */
	struct ann_quota_memory initial;
	ann_quota_memory_create(&initial, index->maintenance.quota);
	if (use_reserve) {
		initial.reserved = index->maintenance.reserved;
		initial.use_reserve = true;
	}
	struct ann_memory alloc = ann_quota_memory_bind(&initial);
	auto *owner = (struct vector_generation_memory *)
		alloc.alloc(alloc.ctx, sizeof(struct vector_generation_memory));
	if (owner == NULL) {
		diag_set(OutOfMemory, sizeof(*owner), "ann_quota_alloc",
			 "VECTOR generation");
		return NULL;
	}
	if (use_reserve)
		index->maintenance.reserved = 0;
	owner->base = initial;
	owner->refs = 1;
	rlist_add_tail_entry(&index->generations, owner, link);
	return &owner->base;
}

/** Views keep allocator contexts alive after the generation is retired. */
static void
vector_generation_unref(struct ann_quota_memory *memory)
{
	auto *owner = (struct vector_generation_memory *)memory;
	if (--owner->refs != 0)
		return;
	assert(memory->blocks == 1 && memory->bytes == sizeof(*owner));
	assert(memory->reserved == 0 && !memory->use_reserve);
	rlist_del_entry(owner, link);
	/* The final free uses the accounting state after freeing owner. */
	struct ann_quota_memory last = *memory;
	struct ann_memory alloc = ann_quota_memory_bind(&last);
	alloc.free(alloc.ctx, owner, sizeof(*owner));
}

/** Count each retained generation once, irrespective of snapshot count. */
static uint64_t
vector_snapshot_bytes(struct memtx_vector_index *index)
{
	uint64_t bytes = 0;
	struct vector_generation_memory *owner;
	rlist_foreach_entry(owner, &index->generations, link) {
		if (&owner->base != index->memory_owner &&
		    &owner->base != index->transient_memory)
			bytes += owner->base.bytes;
	}
	return bytes + index->read_view_memory.bytes;
}

/** TX-thread-local monotonic diagnostic generation counter. */
static uint64_t vector_generation_next;

/** One immutable embedding shared by versions of the same primary key. */
struct vector_group {
	/** Versions retaining this embedding, including rollback versions. */
	struct rlist versions;
	/** Coordinates shared with both graph generations. */
	struct ann_vector *vector;
	/** Recyclable storage label, independent of a graph slot. */
	uint64_t label;
	/** Number of bindings not explicitly retired by rollback or DML. */
	uint32_t live_count;
};

/** A tuple version remains independently visible after vector sharing. */
struct vector_binding {
	/** Link in the embedding's version list. */
	struct rlist link;
	/** Referenced tuple version. */
	struct tuple *tuple;
	/** Immutable embedding of this version. */
	struct vector_group *group;
	/** Whether this version participates in visibility checks. */
	bool live;
};

/** DML and rollback can omit either side of a tuple replacement. */
static struct vector_binding *
vector_binding_find(struct memtx_vector_index *index, struct tuple *tuple)
{
	if (tuple == NULL)
		return NULL;
	uint64_t label = ann_tuple_map_find(&index->tuples, tuple);
	return label == 0 ? NULL :
		(struct vector_binding *)index->tuples.values[label - 1];
}

static struct vector_group *
vector_group_get(struct memtx_vector_index *index, uint64_t label)
{
	return (struct vector_group *)ann_tuple_map_get(&index->groups, label);
}

/** Visibility is shared while each generation keeps its own graph slots. */
static void
vector_group_set_live(struct memtx_vector_index *index,
		      struct vector_group *group)
{
	index->ops->set_live(index->backend, group->label,
				group->live_count != 0);
	if (index->builder != NULL)
		index->ops->set_live(index->builder, group->label,
					group->live_count != 0);
}

/** A retired version cannot hide another version sharing its embedding. */
static void
vector_binding_set_live(struct memtx_vector_index *index,
			struct vector_binding *binding, bool live)
{
	if (binding->live == live)
		return;
	binding->live = live;
	if (live)
		++binding->group->live_count;
	else
		--binding->group->live_count;
	if (binding->group->live_count == (live ? 1u : 0u))
		vector_group_set_live(index, binding->group);
}

/** Background maintenance holds the index until private cleanup completes. */
static int
vector_auto_rebuild_f(va_list ap);

/** Recheck after wakeup: DDL or slot reuse may have removed the work. */
static bool
vector_needs_rebuild(struct memtx_vector_index *index)
{
	if (index->transient_memory != NULL)
		return false;
	struct index_def *def = index->base.def;
	struct space *space = space_by_id(def->space_id);
	if (space == NULL || space_index(space, def->iid) != &index->base)
		return false;
	uint64_t size;
	uint64_t garbage = index->ops->reclaimable(index->backend, &size);
	return garbage >= 64 && garbage * 4 >= size;
}

/** Schedule without yielding in a statement rollback or story GC. */
static void
vector_schedule_rebuild(struct memtx_vector_index *index)
{
	if (!box_is_configured() || index->gc_fiber != NULL ||
	    !vector_needs_rebuild(index))
		return;
	/* Scheduling is best-effort and can run while rolling back an error. */
	struct diag saved;
	diag_create(&saved);
	diag_move(diag_get(), &saved);
	struct fiber *worker =
		fiber_new_system("vector.gc", vector_auto_rebuild_f);
	diag_move(&saved, diag_get());
	if (worker == NULL)
		return;
	index_ref(&index->base);
	index->gc_fiber = worker;
	fiber_set_ctx(worker, index);
	fiber_wakeup(worker);
}

/** Keep maintenance headroom outside the quota available to user writes. */
static bool
vector_reserve_maintenance(struct memtx_vector_index *index)
{
	uint64_t size;
	uint64_t reusable = index->ops->reclaimable(index->backend, &size);
	uint64_t peak = MAX(index->embedding_peak,
			    (uint64_t)index->groups.live_count + 1);
	uint64_t limit = 2 * peak + 64;
	if (reusable == 0 && size >= limit) {
		vector_schedule_rebuild(index);
		return false;
	}
	if (index->builder != NULL) {
		reusable = index->ops->reclaimable(index->builder, &size);
		return (reusable != 0 || size < limit) &&
		       index->builder_inserts < index->builder_insert_limit;
	}
	size_t charged = index->memory_owner->charged;
	if (charged > (QUOTA_MAX - 65536) / 4)
		return false;
	return ann_quota_memory_reserve(&index->maintenance,
					charged * 4 + 65536);
}

/** Read context shared by the ANN candidate predicate. */
struct vector_index_filter_ctx {
	/** Index whose label map is read. */
	struct memtx_vector_index *index;
	/** Space needed for memtx version clarification. */
	struct space *space;
	/** Transaction whose visible version is selected. */
	struct txn *txn;
	/** Shared search budget, including version-list traversal. */
	struct ann_search_control *control;
	/** First budget failure detected inside a predicate. */
	enum ann_status status;
	/** Optional one-based unsigned field number. */
	uint32_t fieldno;
	/** Sorted membership set, owned by the fiber region. */
	const uint64_t *values;
	/** Number of membership values. */
	uint32_t value_count;
};

/** Resolve a graph node to its own visible tuple, not its latest payload. */
static struct tuple *
vector_visible_tuple(struct vector_index_filter_ctx *filter, uint64_t label)
{
	struct vector_group *group = vector_group_get(filter->index, label);
	if (group == NULL)
		return NULL;
	struct vector_binding *binding;
	rlist_foreach_entry(binding, &group->versions, link) {
		filter->status = ann_search_control_step(filter->control);
		if (filter->status != ANN_OK)
			return NULL;
		if (!binding->live)
			continue;
		struct tuple *visible = memtx_tx_tuple_clarify(
			filter->txn, filter->space, &filter->index->base,
			binding->tuple);
		if (visible == binding->tuple)
			return visible;
	}
	return NULL;
}

/** Apply visibility and the optional unsigned-field predicate. */
static bool
vector_index_filter(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	(void)vector;
	struct vector_index_filter_ctx *filter =
		(struct vector_index_filter_ctx *)ctx;
	struct tuple *tuple = vector_visible_tuple(filter, label);
	if (tuple == NULL) {
		++filter->index->stat.filtered_candidates;
		return false;
	}
	if (filter->fieldno == 0)
		return true;
	const char *field = tuple_field(tuple, filter->fieldno - 1);
	if (field == NULL || mp_typeof(*field) != MP_UINT) {
		++filter->index->stat.filtered_candidates;
		return false;
	}
	uint64_t value = mp_decode_uint(&field);
	uint32_t lo = 0, hi = filter->value_count;
	while (lo < hi) {
		uint32_t mid = lo + (hi - lo) / 2;
		if (filter->values[mid] < value)
			lo = mid + 1;
		else
			hi = mid;
	}
	bool accepted = lo < filter->value_count &&
			filter->values[lo] == value;
	if (!accepted)
		++filter->index->stat.filtered_candidates;
	return accepted;
}

static int
vector_u64_compare(const void *left, const void *right)
{
	uint64_t a = *(const uint64_t *)left;
	uint64_t b = *(const uint64_t *)right;
	return (a > b) - (a < b);
}

/** Report a backend failure through the Tarantool diagnostic area. */
static int
vector_index_diag(enum ann_status status, const char *what)
{
	if (status == ANN_OK)
		return 0;
	if (status == ANN_OUT_OF_MEMORY) {
		diag_set(OutOfMemory, 0, "vector index", what);
	} else if (status == ANN_TIMEOUT) {
		if (box_check_slice() == 0)
			diag_set(ClientError, ER_TIMEOUT);
	} else if (status == ANN_WORK_LIMIT) {
		diag_set(ClientError, ER_VECTOR_WORK_LIMIT);
	} else if (status == ANN_INVALID) {
		diag_set(IllegalParams, "Invalid input for VECTOR %s", what);
	} else if (status == ANN_STOPPED) {
		diag_set(FiberIsCancelled);
	} else {
		diag_set(IllegalParams,
			 tt_sprintf("vector index: %s: status %d", what,
				    (int)status));
	}
	return -1;
}

/** Read the system monotonic clock rather than the cached event-loop time. */
static uint64_t
vector_index_now_ns(void *ctx)
{
	(void)ctx;
	return clock_monotonic64();
}

/** Apply the query deadline to work done outside the ANN backend. */
static int
vector_index_check_deadline(uint64_t deadline)
{
	if (vector_index_now_ns(NULL) < deadline)
		return 0;
	diag_set(ClientError, ER_TIMEOUT);
	return -1;
}

/** Cancellation is safe to check in a USearch noexcept traversal. */
static bool
vector_index_should_stop(void *ctx)
{
	(void)ctx;
	return fiber_is_cancelled();
}

/** Bound client ANN work by the current fiber slice. */
static struct ann_search_control
vector_index_control(void)
{
	struct ann_search_control control = {};
	control.work_limit = 1ULL << 32;
	control.now_ns = vector_index_now_ns;
	control.should_stop = vector_index_should_stop;
	/* Recovery can rebuild an index for longer than a client slice. */
	if (!box_is_configured())
		return control;
	double deadline = cord()->call_time + cord()->slice.err;
	if (std::isfinite(deadline) && deadline > 0 &&
	    deadline < (double)UINT64_MAX / 1000000000.0)
		control.deadline_ns = (uint64_t)(deadline * 1000000000.0);
	return control;
}

static int
memtx_vector_index_get_internal(struct index *base, const char *key,
				uint32_t part_count, struct tuple **result,
				bool is_rw)
{
	(void)base;
	(void)key;
	(void)part_count;
	(void)result;
	(void)is_rw;
	diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index", "get()");
	return -1;
}

static struct iterator *
memtx_vector_index_create_iterator(struct index *base, enum iterator_type type,
				   const char *key, uint32_t part_count,
				   const char *pos)
{
	(void)base;
	(void)type;
	(void)key;
	(void)part_count;
	(void)pos;
	diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index", "pairs()");
	return NULL;
}

/** VECTOR has no stable positional continuation under concurrent writes. */
static struct iterator *
memtx_vector_index_create_iterator_with_offset(
	struct index *base, enum iterator_type type, const char *key,
	uint32_t part_count, const char *pos, uint32_t offset)
{
	(void)offset;
	return memtx_vector_index_create_iterator(base, type, key,
						  part_count, pos);
}

/** Decode an array or packed embedding into canonical search coordinates. */
static int
memtx_vector_decode_query(const struct index_def *def, const char *data,
			  float *out)
{
	uint32_t dimension = def->opts.dimension;
	if (data == NULL)
		goto invalid;

	if (mp_typeof(*data) == MP_EXT) {
		uint32_t size;
		int8_t type;
		const char *bytes = mp_decode_ext(&data, &type, &size);
		if (type != MP_EMBEDDING || size != dimension * sizeof(float))
			goto invalid;
		for (uint32_t i = 0; i < dimension; ++i)
			out[i] = embedding_f32le_load(bytes, i);
	} else {
		if (mp_typeof(*data) != MP_ARRAY ||
		    mp_decode_array(&data) != dimension)
			goto invalid;
		for (uint32_t i = 0; i < dimension; ++i) {
			double value;
			if (mp_read_double(&data, &value) != 0 ||
			    embedding_f32_from_double(value, &out[i]) != 0)
				goto invalid;
		}
	}
	return 0;
invalid:
	diag_set(IllegalParams, "VECTOR query must contain %u finite float32 "
		 "coordinates", dimension);
	return -1;
}

/** Validate coordinates when the request can skip backend search entirely. */
static int
memtx_vector_validate_query(const struct index_def *def, const float *v)
{
	enum ann_metric metric = (enum ann_metric)def->opts.vector_distance;
	if (ann_vector_validate_f32(v, def->opts.dimension, metric) == ANN_OK)
		return 0;
	if (metric == ANN_COSINE)
		diag_set(IllegalParams, "Cosine distance requires a finite, "
			 "nonzero vector");
	else
		diag_set(IllegalParams, "VECTOR coordinates must be finite");
	return -1;
}

/** Compare primary keys retained by the coordinate owners of two candidates. */
static int
memtx_vector_compare_candidates(const struct ann_candidate *a,
				const struct ann_candidate *b, void *key_def)
{
	/*
	 * A coordinate owner may precede the visible tuple, but coordinates
	 * are shared only among tuples with the same primary key.
	 */
	auto *left = (struct tuple *)ann_vector_owner(a->vector);
	auto *right = (struct tuple *)ann_vector_owner(b->vector);
	return tuple_compare(left, HINT_NONE, right, HINT_NONE,
			     (struct key_def *)key_def);
}

/** Use the earlier of the requested timeout and the fiber slice. */
static struct ann_search_control
memtx_vector_search_control(uint64_t deadline)
{
	struct ann_search_control control = vector_index_control();
	if (control.deadline_ns == 0 || deadline < control.deadline_ns)
		control.deadline_ns = deadline;
	struct errinj *inj = errinj(ERRINJ_VECTOR_WORK_LIMIT, ERRINJ_INT);
	if (inj != NULL && inj->iparam > 0)
		control.work_limit = inj->iparam;
	return control;
}

/** Report the deadline that stopped the search or its visibility filter. */
static int
memtx_vector_search_diag(enum ann_status status,
			 const struct ann_search_control *control,
			 uint64_t deadline)
{
	if (status == ANN_TIMEOUT) {
		if (control->deadline_ns < deadline)
			diag_set(FiberSliceIsExceeded);
		else
			diag_set(ClientError, ER_TIMEOUT);
		return -1;
	}
	return vector_index_diag(status, "search");
}

/** Materialize visible tuples and optionally their distances. */
static int
memtx_vector_index_search(struct index *base, const char *key,
			  const struct memtx_vector_search_opts *request,
			  struct port *port, double *distances)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	struct txn *txn = in_txn();
	if (request->limit > 1024) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index",
			 "limits above 1024");
		return -1;
	}
	if (!std::isfinite(request->timeout) || request->timeout <= 0 ||
	    request->timeout > 30) {
		diag_set(IllegalParams, "VECTOR timeout must be in (0, 30]");
		return -1;
	}
	if (request->ef_search > 8192) {
		diag_set(IllegalParams, "VECTOR ef_search must be in "
			 "[1, 8192]");
		return -1;
	}
	if ((request->filter == NULL) != (request->filter_fieldno == 0)) {
		diag_set(IllegalParams, "VECTOR filter requires field and "
			 "values");
		return -1;
	}
	uint64_t started = vector_index_now_ns(NULL);
	uint64_t deadline = started +
			(uint64_t)(request->timeout * 1000000000.0);
	++index->stat.search_requests;
	struct region *region = &fiber()->gc;
	RegionGuard region_guard(region);
	size_t size;
	float *query = NULL;
	enum ann_status status = ANN_OK;
	struct ann_candidate *candidates = NULL;
	struct ann_filter filter = {};
	struct ann_search_control control = {};
	struct ann_hnsw_search_opts algorithm = {};
	struct ann_search_opts opts = {};
	struct ann_search_stats search_stats = {};
	uint32_t count = 0;
	int rc = 0;
	struct vector_index_filter_ctx filter_ctx = {};
	filter_ctx.index = index;
	filter_ctx.space = space_by_id(base->def->space_id);
	filter_ctx.txn = txn;
	filter_ctx.control = &control;
	filter_ctx.fieldno = request->filter_fieldno;
	if (request->filter != NULL) {
		const char *data = request->filter;
		if (mp_typeof(*data) != MP_ARRAY) {
			diag_set(IllegalParams, "VECTOR filter values must be "
				 "an array");
			goto fail;
		}
		filter_ctx.value_count = mp_decode_array(&data);
		if (filter_ctx.value_count > 65536) {
			diag_set(IllegalParams, "VECTOR filter accepts at most "
				 "65536 values");
			goto fail;
		}
		uint64_t *values = NULL;
		if (filter_ctx.value_count != 0) {
			values = region_alloc_array(region, uint64_t,
						    filter_ctx.value_count,
						    &size);
			if (values == NULL) {
				diag_set(OutOfMemory, size,
					 "region_alloc_array", "filter values");
				goto fail;
			}
		}
		for (uint32_t i = 0; i < filter_ctx.value_count; ++i) {
			if ((i & 1023) == 0 &&
			    vector_index_check_deadline(deadline) != 0)
				goto fail;
			if (data >= request->filter_end ||
			    mp_typeof(*data) != MP_UINT) {
				diag_set(IllegalParams, "VECTOR filter values "
					 "must be unsigned integers");
				goto fail;
			}
			values[i] = mp_decode_uint(&data);
		}
		if (data != request->filter_end) {
			diag_set(IllegalParams, "Trailing data after VECTOR "
				 "filter");
			goto fail;
		}
		if (filter_ctx.value_count > 1)
			qsort(values, filter_ctx.value_count, sizeof(*values),
			      vector_u64_compare);
		filter_ctx.values = values;
	}
	query = region_alloc_array(region, float, index->dimension, &size);
	if (query == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "query");
		goto fail;
	}
	if (memtx_vector_decode_query(base->def, key, query) != 0)
		goto fail;
	if (vector_index_check_deadline(deadline) != 0)
		goto fail;
	if (box_check_slice() != 0)
		goto fail;
	if (request->limit == 0 ||
	    (request->filter != NULL && filter_ctx.value_count == 0)) {
		if (memtx_vector_validate_query(base->def, query) != 0)
			goto fail;
		goto out;
	}
	candidates = region_alloc_array(region, struct ann_candidate,
					request->limit, &size);
	if (candidates == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "candidates");
		goto fail;
	}
	filter.accept = vector_index_filter;
	filter.ctx = &filter_ctx;
	control = memtx_vector_search_control(deadline);
	algorithm.expansion = request->ef_search != 0 ?
		request->ef_search : base->def->opts.vector_ef_search;
	algorithm.compare_equal = memtx_vector_compare_candidates;
	algorithm.compare_ctx = base->def->pk_def;
	opts.candidate_limit = request->limit;
	opts.query_dimension = index->dimension;
	opts.filter = &filter;
	opts.control = &control;
	opts.algorithm = &algorithm;
	opts.stats = &search_stats;
	status = index->ops->search(index->backend, query, &opts,
					candidates, &count);
	if (filter_ctx.status != ANN_OK)
		status = filter_ctx.status;
	index->stat.visited_candidates += search_stats.computed_distances;
	index->stat.expanded_nodes += search_stats.expanded_nodes;
	index->stat.search_restarts += search_stats.restarts;
	if (status == ANN_INVALID &&
	    memtx_vector_validate_query(base->def, query) != 0)
		goto fail;
	if (memtx_vector_search_diag(status, &control, deadline) != 0)
		goto fail;
	memtx_tx_track_full_scan(txn, filter_ctx.space, base);
	for (uint32_t i = 0; i < count; ++i) {
		struct tuple *tuple = vector_visible_tuple(
			&filter_ctx, candidates[i].label);
		if (tuple == NULL) {
			assert(filter_ctx.status != ANN_OK);
			memtx_vector_search_diag(filter_ctx.status, &control,
						 deadline);
			goto fail;
		}
		port_c_add_tuple(port, tuple);
		if (distances != NULL)
			distances[i] = candidates[i].distance;
	}
	goto out;
fail:
	rc = -1;
	++index->stat.search_errors;
	if (box_error_code(diag_last_error(diag_get())) == ER_TIMEOUT)
		++index->stat.search_timeouts;
out:
	uint64_t temporary_bytes = region_used(region) - region_guard.used;
	if (temporary_bytes > index->temporary_peak)
		index->temporary_peak = temporary_bytes;
	index->stat.search_work += control.work_done;
	index->stat.search_duration_ns += vector_index_now_ns(NULL) - started;
	return rc;
}

int
memtx_vector_index_select(struct index *index, const char *key,
			  const struct memtx_vector_search_opts *opts,
			  struct port *port, double *distances)
{
	struct index_weak_ref ref;
	index_weak_ref_create(&ref, index);
	index_ref(index);
	struct port result;
	port_c_create(&result);
	int rc = memtx_vector_index_search(index, key, opts, &result,
					   distances);
	if (rc == 0) {
		const struct port_c_entry *entry = port_get_c_entries(&result);
		while (entry != NULL) {
			rc = box_check_slice();
			if (rc != 0)
				break;
			/* Tuple preparation may replace the space. */
			struct space *space = index_weak_ref_get_space(&ref);
			if (space == NULL)
				break;
			struct tuple *tuple = entry->tuple;
			rc = memtx_prepare_result_tuple(space, &tuple);
			if (rc != 0)
				break;
			port_c_add_tuple(port, tuple);
			entry = entry->next;
		}
	}
	port_destroy(&result);
	index_unref(index);
	return rc;
}

/** DROP can leave the maintenance fiber to free the whole index. */
static void
vector_maintenance_unref(struct memtx_vector_index *index)
{
	if (index->base.refs == 1) {
		ann_quota_memory_start_gc(index->memory_owner);
		ann_quota_memory_start_gc(&index->common_memory);
		ann_quota_memory_start_gc(&index->vector_memory);
	}
	index_unref(&index->base);
}

/** Use the index definition for both the initial and replacement graphs. */
static enum ann_status
vector_backend_new(struct memtx_vector_index *index,
		   struct ann_quota_memory *owner, struct ann_backend **backend)
{
	const struct index_opts *opts = &index->base.def->opts;
	struct ann_memory memory = ann_quota_memory_bind(owner);
	struct ann_config config = {};
	config.dimension = opts->dimension;
	switch (opts->vector_distance) {
	case VECTOR_INDEX_DISTANCE_L2:
		config.metric = ANN_L2;
		break;
	case VECTOR_INDEX_DISTANCE_COSINE:
		config.metric = ANN_COSINE;
		break;
	case VECTOR_INDEX_DISTANCE_IP:
		config.metric = ANN_IP;
		break;
	default:
		unreachable();
	}
	struct ann_hnsw_config algorithm = {
		opts->vector_m,
		opts->vector_ef_construction,
		opts->vector_ef_search,
	};
	config.algorithm = &algorithm;
	return index->ops->create(&config, &memory, backend);
}

int
memtx_vector_index_rebuild(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	if (index->transient_memory != NULL) {
		diag_set(ClientError, ER_MODIFY_INDEX, base->def->name,
			 base->def->space_name,
			 "VECTOR rebuild is in progress");
		return -1;
	}
	if (!vector_reserve_maintenance(index)) {
		++index->stat.rebuild_errors;
		diag_set(OutOfMemory, 0, "vector index", "rebuild reserve");
		return -1;
	}
	struct ann_quota_memory *owner = vector_generation_new(index, true);
	if (owner == NULL) {
		++index->stat.rebuild_errors;
		return -1;
	}
	struct ann_backend *replacement = NULL;
	struct ann_search_control control = vector_index_control();
	struct index_weak_ref ref;
	index_weak_ref_create(&ref, base);
	uint32_t end = index->groups.count;
	int64_t yield_deadline = clock_monotonic64() + 1000000;
	int rc = -1;
	index_ref(base);
	index->transient_memory = owner;
	index->builder_inserts = 0;
	index->builder_insert_limit = MAX(64, index->groups.live_count / 4);
	enum ann_status status = vector_backend_new(index, owner, &replacement);
	if (status != ANN_OK)
		goto fail_status;
	index->builder = replacement;
	owner->use_reserve = false;
	for (uint32_t i = 0; i < end; ++i) {
		if (fiber_check_slice() != 0)
			goto out;
		bool must_yield = clock_monotonic64() >= yield_deadline;
		ERROR_INJECT(ERRINJ_VECTOR_REBUILD_DELAY, {
			must_yield = true;
		});
		if (must_yield) {
			ERROR_INJECT_YIELD(ERRINJ_VECTOR_REBUILD_DELAY);
			fiber_sleep(0);
			if (fiber_is_cancelled()) {
				diag_set(FiberIsCancelled);
				goto out;
			}
			if (!index_weak_ref_check(&ref)) {
				diag_set(ClientError, ER_MODIFY_INDEX,
					 base->def->name, base->def->space_name,
					 "VECTOR replaced during rebuild");
				goto out;
			}
			control = vector_index_control();
			yield_deadline = clock_monotonic64() + 1000000;
		}
		struct vector_group *group = vector_group_get(index, i + 1);
		if (group == NULL ||
		    index->ops->contains(replacement, group->label))
			continue;
		struct ann_change *change = NULL;
		owner->use_reserve = true;
		status = index->ops->prepare_shared(
			replacement, group->label, group->vector, &change);
		if (status == ANN_OK) {
			status = index->ops->apply(change, &control);
			if (status != ANN_OK)
				index->ops->rollback(change);
			index->ops->finish(change);
		}
		owner->use_reserve = false;
		if (status != ANN_OK)
			goto fail_status;
		index->ops->set_live(replacement, group->label,
					group->live_count != 0);
		if (owner->bytes > index->temporary_peak)
			index->temporary_peak = owner->bytes;
	}
	ann_quota_memory_reserve(owner, 0);
	SWAP(index->backend, replacement);
	SWAP(index->memory_owner, owner);
	index->generation = ++vector_generation_next;
	index->transient_memory = owner;
	rc = 0;
	goto out;
fail_status:
	vector_index_diag(status, "rebuild");
out:
	index->builder = NULL;
	owner->use_reserve = false;
	ann_quota_memory_reserve(owner, 0);
	ann_quota_memory_start_gc(owner);
	ERROR_INJECT_YIELD(ERRINJ_VECTOR_REBUILD_GC_DELAY);
	index->ops->destroy(replacement);
	ann_quota_memory_stop_gc(owner);
	index->transient_memory = NULL;
	vector_generation_unref(owner);
	if (rc == 0) {
		++index->stat.rebuilds;
		if (index_weak_ref_check(&ref))
			vector_schedule_rebuild(index);
	} else {
		++index->stat.rebuild_errors;
	}
	vector_maintenance_unref(index);
	return rc;
}

static int
vector_auto_rebuild_f(va_list ap)
{
	(void)ap;
	struct memtx_vector_index *index = (struct memtx_vector_index *)
		fiber_get_ctx(fiber());
	int rc = -1;
	if (vector_needs_rebuild(index))
		rc = memtx_vector_index_rebuild(&index->base);
	index->gc_fiber = NULL;
	if (rc == 0)
		vector_schedule_rebuild(index);
	vector_maintenance_unref(index);
	return 0;
}

/** Navigation references may outlive the tuple binding released by MVCC. */
static void
vector_release_tuple(void *tuple)
{
	tuple_unref((struct tuple *)tuple);
}

/** Get packed coordinates of the dimension required by the index. */
static const char *
vector_tuple_data(const struct index_def *def, struct tuple *tuple)
{
	const char *field = tuple_field_by_part(tuple, def->key_def->parts,
						MULTIKEY_NONE);
	uint32_t size;
	int8_t type;
	const char *packed = NULL;
	if (field != NULL && mp_typeof(*field) == MP_EXT)
		packed = mp_decode_ext(&field, &type, &size);
	if (packed == NULL || type != MP_EMBEDDING ||
	    size % sizeof(float) != 0) {
		diag_set(IllegalParams, "VECTOR index requires an embedding");
		return NULL;
	}
	uint32_t dimension = size / sizeof(float);
	if (dimension != def->opts.dimension) {
		diag_set(IllegalParams, "VECTOR index expects %u coordinates, "
			 "got %u", def->opts.dimension, dimension);
		return NULL;
	}
	return packed;
}

/** Share only within one primary-key history, never between distinct rows. */
static enum ann_status
vector_prepare_group(struct memtx_vector_index *index, struct tuple *tuple,
		     const char *packed, struct vector_binding *prev,
		     struct vector_group **out)
{
	const struct index_def *def = index->base.def;
	size_t size = index->dimension * sizeof(float);
	if (prev != NULL &&
	    tuple_compare(prev->tuple, HINT_NONE, tuple, HINT_NONE,
			  def->pk_def) == 0 &&
	    memcmp(packed, ann_vector_data(prev->group->vector), size) == 0) {
		*out = prev->group;
		return ANN_OK;
	}
	if (!vector_reserve_maintenance(index))
		return ANN_OUT_OF_MEMORY;
	enum ann_status status = ann_tuple_map_prepare(&index->groups);
	if (status != ANN_OK)
		return status;
	struct ann_memory memory = index->groups.memory;
	struct vector_group *group = (struct vector_group *)
		memory.alloc(memory.ctx, sizeof(*group));
	if (group == NULL)
		return ANN_OUT_OF_MEMORY;
	rlist_create(&group->versions);
	group->live_count = 0;
	struct ann_memory vector_memory =
		ann_quota_memory_bind(&index->vector_memory);
	group->vector = ann_vector_borrow(
		&vector_memory, packed, index->dimension, tuple,
		vector_release_tuple);
	if (group->vector == NULL) {
		memory.free(memory.ctx, group, sizeof(*group));
		return ANN_OUT_OF_MEMORY;
	}
	tuple_ref(tuple);
	group->label = ann_tuple_map_insert(&index->groups, group);
	*out = group;
	return ANN_OK;
}

/** Result extending a regular memtx result with rollback state. */
struct vector_replace_result {
	/** Positional result returned to the transaction manager. */
	struct memtx_index_replace_result base;
	/** Unresolved graph changes in the published and rebuilding graphs. */
	struct ann_change *changes[2];
	/** Binding for the tuple removed in this statement, if any. */
	struct vector_binding *old;
	/** Binding reactivated by a physical history rebind, if any. */
	struct vector_binding *existing;
	/** New binding whose publication is covered by this statement. */
	struct vector_binding *added;
	/** Visibility of the removed tuple before this statement. */
	bool old_live;
	/** Visibility of the reactivated tuple before this statement. */
	bool existing_live;
};

/** Release a tuple binding and optionally reclaim its slot. */
static void
vector_binding_remove(struct memtx_vector_index *index,
		      struct vector_binding *binding, bool reclaim_graph);

/** Stage a tuple change in both active graph generations. */
static int
vector_replace(struct memtx_vector_index *index, struct tuple *old_tuple,
	       struct tuple *new_tuple, struct tuple *source,
	       struct vector_replace_result *result)
{
	result->base.replaced = {old_tuple, HINT_NONE};
	result->base.successor = memtx_index_entry_null;
	result->base.inserted = {new_tuple, HINT_NONE};
	if (old_tuple == new_tuple)
		return 0;
	struct vector_binding *old = vector_binding_find(index, old_tuple);
	struct vector_binding *existing = vector_binding_find(index, new_tuple);
	if (old_tuple != NULL && old == NULL)
		return vector_index_diag(ANN_NOT_FOUND, "old tuple");

	struct ann_memory memory = index->tuples.memory;
	struct vector_binding *binding = NULL;
	struct vector_group *group = NULL;
	bool new_group = false;
	enum ann_status status = ANN_OK;
	if (new_tuple != NULL && existing == NULL) {
		const char *packed = vector_tuple_data(index->base.def,
						       new_tuple);
		if (packed == NULL)
			return -1;
		status = ann_tuple_map_prepare(&index->tuples);
		if (status != ANN_OK)
			goto fail;
		binding = (struct vector_binding *)
			memory.alloc(memory.ctx, sizeof(*binding));
		if (binding == NULL) {
			status = ANN_OUT_OF_MEMORY;
			goto fail;
		}
		struct vector_binding *prev = source == old_tuple ? old :
			vector_binding_find(index, source);
		status = vector_prepare_group(index, new_tuple, packed, prev,
					      &group);
		if (status != ANN_OK)
			goto fail;
		new_group = rlist_empty(&group->versions);
		if (new_group) {
			struct ann_search_control control =
				vector_index_control();
			struct ann_backend *backends[] = {
				index->backend, index->builder,
			};
			for (int i = 0; i < 2 && backends[i] != NULL; ++i) {
				status = index->ops->prepare_shared(
					backends[i], group->label,
					group->vector, &result->changes[i]);
				if (status == ANN_OK)
					status = index->ops->apply(
						result->changes[i], &control);
				if (status != ANN_OK)
					goto fail;
			}
		}
	}

	/* Bindings publish only after every graph has accepted the write. */
	result->old = old;
	result->existing = existing;
	result->added = binding;
	result->old_live = old != NULL && old->live;
	result->existing_live = existing != NULL && existing->live;
	if (old != NULL &&
	    (!memtx_tx_manager_use_mvcc_engine || binding == NULL))
		vector_binding_set_live(index, old, false);
	if (existing != NULL)
		vector_binding_set_live(index, existing, true);
	if (binding != NULL) {
		binding->tuple = new_tuple;
		binding->group = group;
		binding->live = true;
		rlist_add_entry(&group->versions, binding, link);
		if (++group->live_count == 1 && !new_group)
			vector_group_set_live(index, group);
		uint64_t label =
			ann_tuple_map_insert(&index->tuples, new_tuple);
		index->tuples.values[label - 1] = (uintptr_t)binding;
		tuple_ref(new_tuple);
	}
	return 0;

fail:
	if (status == ANN_INVALID && new_group &&
	    index->base.def->opts.vector_distance ==
	    VECTOR_INDEX_DISTANCE_COSINE &&
	    ann_vector_validate_le(ann_vector_data(group->vector),
				   index->dimension, ANN_COSINE) != ANN_OK) {
		diag_set(IllegalParams, "Cosine distance requires a finite, "
			 "nonzero vector");
	} else {
		vector_index_diag(status, "replace");
	}
	for (int i = 1; i >= 0; --i) {
		index->ops->rollback(result->changes[i]);
		index->ops->finish(result->changes[i]);
	}
	if (new_group) {
		ann_tuple_map_release_label(&index->groups, group->label);
		ann_vector_unref(group->vector);
		memory.free(memory.ctx, group, sizeof(*group));
	}
	if (binding != NULL)
		memory.free(memory.ctx, binding, sizeof(*binding));
	return -1;
}

/** Resolve graph savepoints at the end of the non-yielding memtx statement. */
static void
vector_replace_finish(struct memtx_vector_index *index,
		      struct vector_replace_result *result, bool rollback)
{
	bool added_to_builder = result->changes[1] != NULL;
	for (int i = 1; i >= 0; --i) {
		if (rollback)
			index->ops->rollback(result->changes[i]);
		index->ops->finish(result->changes[i]);
	}
	if (rollback) {
		if (result->added != NULL)
			vector_binding_remove(index, result->added, false);
		if (result->old != NULL)
			vector_binding_set_live(index, result->old,
						result->old_live);
		if (result->existing != NULL)
			vector_binding_set_live(index, result->existing,
						result->existing_live);
	} else if (result->added != NULL) {
		index->embedding_peak = MAX(index->embedding_peak,
					    (uint64_t)index->groups.live_count);
		if (added_to_builder)
			++index->builder_inserts;
	}
}

/** Replace a binding and retain its undo state if requested. */
static int
memtx_vector_index_replace(struct index *base, struct tuple *old_tuple,
			   struct tuple *new_tuple, struct tuple *source,
			   enum dup_replace_mode mode, struct rlist *results)
{
	(void)mode;
	auto *index = (struct memtx_vector_index *)base;
	struct vector_replace_result local;
	struct vector_replace_result *result = &local;
	if (results != NULL) {
		rlist_create(results);
		result = xregion_alloc_object(&fiber()->gc,
					      struct vector_replace_result);
	}
	*result = {};
	if (vector_replace(index, old_tuple, new_tuple, source, result) != 0)
		return -1;
	if (results != NULL)
		rlist_add_tail(results, &result->base.link);
	else
		vector_replace_finish(index, result, false);
	return 0;
}

void
memtx_vector_index_replace_finish(struct index *base, struct rlist *results,
				  bool rollback)
{
	auto *result = rlist_first_entry(results, struct vector_replace_result,
					 base.link);
	vector_replace_finish((struct memtx_vector_index *)base, result,
			      rollback);
}

/** Add a binding while populating an index. */
static int
memtx_vector_index_replace_entry(struct index *base, struct tuple *old_tuple,
				 struct memtx_index_entry new_entry,
				 enum dup_replace_mode mode,
				 struct memtx_index_entry *replaced,
				 struct memtx_index_entry *successor)
{
	(void)old_tuple;
	if (memtx_vector_index_replace(base, NULL, new_entry.tuple, NULL, mode,
				       NULL) != 0)
		return -1;
	*replaced = memtx_index_entry_null;
	*successor = memtx_index_entry_null;
	return 0;
}

/** Retire a binding without removing its routing node. */
static int
memtx_vector_index_delete_entry(struct index *base,
				struct memtx_index_entry entry,
				struct memtx_index_entry *removed)
{
	if (memtx_vector_index_replace(base, entry.tuple, NULL, NULL,
				       DUP_REPLACE, NULL) != 0)
		return -1;
	*removed = {entry.tuple, HINT_NONE};
	return 0;
}

/** Pin a backend snapshot and the coordinate allocation owner. */
static struct memtx_vector_snapshot *
memtx_vector_snapshot_new(struct index *base)
{
	auto *index = (struct memtx_vector_index *)base;
	struct ann_memory memory =
		ann_quota_memory_bind(&index->read_view_memory);
	auto *view = (struct memtx_vector_snapshot *)
		memory.alloc(memory.ctx, sizeof(struct memtx_vector_snapshot));
	if (view == NULL) {
		diag_set(OutOfMemory, sizeof(*view), "ann_quota_alloc",
			 "VECTOR snapshot");
		return NULL;
	}
	view->index = index;
	view->source_memory = index->memory_owner;
	enum ann_status status = index->ops->snapshot(index->backend, &memory,
						     &view->backend);
	if (vector_index_diag(status, "read view") != 0) {
		memory.free(memory.ctx, view, sizeof(*view));
		return NULL;
	}
	index_ref(base);
	auto *owner = (struct vector_generation_memory *)view->source_memory;
	assert(owner->refs < UINT32_MAX);
	++owner->refs;
	return view;
}

/** Release a snapshot and its generation and coordinate pins. */
static void
memtx_vector_snapshot_delete(struct memtx_vector_snapshot *view)
{
	struct memtx_vector_index *index = view->index;
	index->ops->destroy(view->backend);
	struct ann_memory memory =
		ann_quota_memory_bind(&index->read_view_memory);
	vector_generation_unref(view->source_memory);
	memory.free(memory.ctx, view, sizeof(*view));
	index_unref(&index->base);
}

/** Search frozen topology through the backend-independent contract. */
static enum ann_status
memtx_vector_snapshot_search(struct memtx_vector_snapshot *view,
			     const float *query,
			     const struct ann_search_opts *opts,
			     struct ann_candidate *out, uint32_t *count)
{
	struct ann_quota_memory scratch;
	ann_quota_memory_create(&scratch, view->index->read_view_memory.quota);
	struct ann_memory memory = ann_quota_memory_bind(&scratch);
	struct ann_search_opts request = *opts;
	request.memory = &memory;
	enum ann_status status = view->index->ops->search(view->backend,
		query, &request, out, count);
	assert(scratch.blocks == 0);
	return status;
}

/** Frozen topology and primary tuple visibility form one read view. */
struct vector_read_view {
	/** Public index read-view interface. */
	struct index_read_view base;
	/** Point lookups resolve frozen tuple versions for graph candidates. */
	struct index_read_view *primary;
	/** Own the primary view if the read-view filter excluded it. */
	bool owns_primary;
	/** Independently pinned CoW graph root and search contexts. */
	struct memtx_vector_snapshot *snapshot;
};

/** Winners refer to vectors held by the frozen graph until the view closes. */
struct vector_read_view_result {
	/** Search and result lookups share one request budget. */
	struct ann_search_control control;
	/** Original request deadline before applying the fiber slice. */
	uint64_t deadline;
	/** Number of winners returned by the graph. */
	uint32_t count;
	/** Next candidate to resolve against the frozen primary index. */
	uint32_t pos;
	/** Candidates ordered by distance and primary key. */
	struct ann_candidate candidates[];
};

/** Predicate context for lookups in the frozen primary index. */
struct vector_read_view_filter {
	/** The graph and primary index captured by this snapshot. */
	struct vector_read_view *view;
	/** Result buffer carrying the traversal budget. */
	struct vector_read_view_result *result;
	/** Preserve the first lookup error across the backend traversal. */
	struct diag diag;
};

/** The opaque cursor holds either a bounded ANN result or a primary cursor. */
struct vector_read_view_iterator {
	/** Public read-view iterator interface. */
	struct index_read_view_iterator_base base;
	/** Materialized bounded search, or NULL for an ALL iterator. */
	struct vector_read_view_result *result;
	/** Primary ALL iterator when no distance order is requested. */
	struct index_read_view_iterator *source;
};

static_assert(sizeof(struct vector_read_view_iterator) <=
	      INDEX_READ_VIEW_ITERATOR_SIZE, "vector read-view iterator size");

/** Resolve the coordinate owner's primary key in the same snapshot. */
static int
vector_read_view_lookup(struct vector_read_view *view,
			struct vector_read_view_result *result,
			const struct ann_vector *vector,
			struct read_view_tuple *raw)
{
	enum ann_status status = ann_search_control_step(&result->control);
	if (status != ANN_OK)
		return memtx_vector_search_diag(status, &result->control,
						result->deadline);
	auto *owner = (struct tuple *)ann_vector_owner(vector);
	const char *key = tuple_extract_key(owner, view->primary->def->key_def,
					    MULTIKEY_NONE, NULL);
	if (key == NULL)
		return -1;
	uint32_t part_count = mp_decode_array(&key);
	return index_read_view_get_raw(view->primary, key, part_count, raw);
}

/** Return 1 for matching coordinates, 0 for a miss, or -1 on error. */
static int
vector_read_view_matches(struct vector_read_view_filter *filter,
			 const struct ann_vector *vector)
{
	struct vector_read_view_result *result = filter->result;
	struct read_view_tuple raw;
	if (vector_read_view_lookup(filter->view, result, vector, &raw) != 0)
		return -1;
	if (raw.data == NULL)
		return 0;
	if (raw.ptr == ann_vector_owner(vector))
		return 1;
	const char *field = tuple_field_raw_by_part(
		tuple_format_runtime, raw.data, NULL,
		filter->view->base.def->key_def->parts, MULTIKEY_NONE);
	uint32_t dimension;
	const char *bytes = field == NULL ? NULL :
		mp_decode_embedding(&field, &dimension);
	if (bytes == NULL || dimension != ann_vector_dimension(vector))
		return 0;
	const char *expected = (const char *)ann_vector_data(vector);
	struct ann_search_control *control = &result->control;
	for (uint32_t i = 0; i < dimension; ++i) {
		enum ann_status status = ann_search_control_step(control);
		if (status != ANN_OK) {
			return memtx_vector_search_diag(status, control,
							result->deadline);
		}
		if (memcmp(bytes, expected, sizeof(float)) != 0)
			return 0;
		bytes += sizeof(float);
		expected += sizeof(float);
	}
	return 1;
}

/** Rejected versions may still be used to navigate the frozen graph. */
static bool
vector_read_view_accept(uint64_t label, const struct ann_vector *vector,
			void *ctx)
{
	(void)label;
	auto *filter = (struct vector_read_view_filter *)ctx;
	if (!diag_is_empty(&filter->diag))
		return false;
	size_t svp = region_used(&fiber()->gc);
	int rc = vector_read_view_matches(filter, vector);
	if (rc < 0)
		diag_move(diag_get(), &filter->diag);
	region_truncate(&fiber()->gc, svp);
	return rc > 0;
}

static void
vector_read_view_free(struct index_read_view *base)
{
	struct vector_read_view *view = (struct vector_read_view *)base;
	if (view->owns_primary)
		index_read_view_delete(view->primary);
	memtx_vector_snapshot_delete(view->snapshot);
	free(view);
}

static void
vector_read_view_iterator_destroy(struct index_read_view_iterator *base)
{
	struct vector_read_view_iterator *it =
		(struct vector_read_view_iterator *)base;
	free(it->result);
	if (it->source != NULL) {
		index_read_view_iterator_destroy(it->source);
		free(it->source);
	}
}

/** Advance through the frozen scan or materialized neighbors. */
static int
vector_read_view_next(struct index_read_view_iterator *base,
		      struct read_view_tuple *out)
{
	struct vector_read_view_iterator *it =
		(struct vector_read_view_iterator *)base;
	if (it->source != NULL)
		return index_read_view_iterator_next_raw(it->source, out);
	struct vector_read_view_result *result = it->result;
	if (result == NULL || result->pos == result->count) {
		*out = read_view_tuple_none();
		return 0;
	}
	const struct ann_vector *vector =
		result->candidates[result->pos++].vector;
	struct vector_read_view *view =
		(struct vector_read_view *)it->base.index;
	return vector_read_view_lookup(view, result, vector, out);
}

static void
vector_read_view_iterator_create(struct index_read_view *view,
				 struct index_read_view_iterator *iterator)
{
	struct vector_read_view_iterator *it =
		(struct vector_read_view_iterator *)iterator;
	memset(it, 0, sizeof(*it));
	it->base.index = view;
	it->base.destroy = vector_read_view_iterator_destroy;
	it->base.next_raw = vector_read_view_next;
	it->base.position = generic_index_read_view_iterator_position;
}

int
memtx_vector_read_view_select(struct index_read_view *base,
			      const char *key, uint32_t part_count,
			      uint32_t limit,
			      struct index_read_view_iterator *iterator)
{
	if (part_count != 1) {
		diag_set(ClientError, ER_EXACT_MATCH, 1, part_count);
		return -1;
	}
	if (limit > 1024) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index",
			 "limits above 1024");
		return -1;
	}
	struct vector_read_view *view = (struct vector_read_view *)base;
	uint64_t deadline = clock_monotonic64() + 1000000000;
	struct region *region = &fiber()->gc;
	RegionGuard region_guard(region);
	size_t size;
	float *query = region_alloc_array(region, float,
					  base->def->opts.dimension, &size);
	if (query == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array",
			 "VECTOR query");
		return -1;
	}
	if (memtx_vector_decode_query(base->def, key, query) != 0)
		return -1;
	struct ann_search_control control =
		memtx_vector_search_control(deadline);
	enum ann_status status = ann_search_control_poll(&control);
	if (memtx_vector_search_diag(status, &control, deadline) != 0)
		return -1;
	vector_read_view_iterator_create(base, iterator);
	if (limit == 0)
		return memtx_vector_validate_query(base->def, query);
	size = sizeof(struct vector_read_view_result) +
	       limit * sizeof(struct ann_candidate);
	auto *result = (struct vector_read_view_result *)
		realloc_with_free(NULL, size);
	if (result == NULL) {
		diag_set(OutOfMemory, size, "realloc_with_free",
			 "VECTOR neighbors");
		return -1;
	}
	memset(result, 0, sizeof(*result));
	result->deadline = deadline;
	result->control = control;
	struct vector_read_view_filter ctx = {view, result, {}};
	diag_create(&ctx.diag);
	struct ann_filter filter = {vector_read_view_accept, &ctx};
	struct ann_hnsw_search_opts algorithm = {
		.expansion = base->def->opts.vector_ef_search,
		.compare_equal = memtx_vector_compare_candidates,
		.compare_ctx = view->primary->def->key_def,
	};
	struct ann_search_opts opts = {};
	opts.candidate_limit = limit;
	opts.query_dimension = base->def->opts.dimension;
	opts.filter = &filter;
	opts.control = &result->control;
	opts.algorithm = &algorithm;
	status = memtx_vector_snapshot_search(view->snapshot, query, &opts,
					      result->candidates,
					      &result->count);
	int rc;
	if (!diag_is_empty(&ctx.diag)) {
		diag_move(&ctx.diag, diag_get());
		rc = -1;
	} else if (status == ANN_INVALID &&
		   memtx_vector_validate_query(base->def, query) != 0) {
		rc = -1;
	} else {
		rc = memtx_vector_search_diag(status, &result->control,
					      deadline);
	}
	if (rc == 0)
		((struct vector_read_view_iterator *)iterator)->result = result;
	else
		free(result);
	return rc;
}

/** Delegate unranked scans to the frozen primary index. */
static int
vector_read_view_create_iterator(struct index_read_view *base,
				 enum iterator_type type, const char *key,
				 uint32_t part_count, const char *pos,
				 struct index_read_view_iterator *iterator)
{
	(void)key;
	if (pos != NULL || type != ITER_ALL || part_count != 0) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR read view",
			 "iteration except an unkeyed ALL scan from the start");
		return -1;
	}
	struct vector_read_view *view = (struct vector_read_view *)base;
	vector_read_view_iterator_create(base, iterator);
	struct vector_read_view_iterator *it =
		(struct vector_read_view_iterator *)iterator;
	it->source = (struct index_read_view_iterator *)
		realloc_with_free(NULL, sizeof(*it->source));
	if (it->source == NULL) {
		diag_set(OutOfMemory, sizeof(*it->source), "realloc_with_free",
			 "VECTOR primary iterator");
		return -1;
	}
	if (index_read_view_create_iterator(view->primary, ITER_ALL,
					    NULL, 0, it->source) != 0) {
		free(it->source);
		it->source = NULL;
		return -1;
	}
	return 0;
}

static int
vector_read_view_get_raw(struct index_read_view *base, const char *key,
			 uint32_t part_count, struct read_view_tuple *out)
{
	(void)key;
	(void)part_count;
	(void)out;
	diag_set(UnsupportedIndexFeature, base->def, "get()");
	return -1;
}

/** Freeze HNSW topology and primary tuple visibility through CoW. */
static struct index_read_view *
memtx_vector_read_view_new(struct index *index)
{
	static const struct index_read_view_vtab vtab = {
		.free = vector_read_view_free,
		.count = generic_index_read_view_count,
		.quantile = generic_index_read_view_quantile,
		.get_raw = vector_read_view_get_raw,
		.create_iterator = vector_read_view_create_iterator,
		.create_iterator_with_offset =
			generic_index_read_view_create_iterator_with_offset,
		.create_arrow_stream =
			generic_index_read_view_create_arrow_stream,
	};
	auto *view = (struct vector_read_view *)
		realloc_with_free(NULL, sizeof(struct vector_read_view));
	if (view == NULL) {
		diag_set(OutOfMemory, sizeof(*view), "malloc",
			 "VECTOR read view");
		return NULL;
	}
	view->primary = NULL;
	view->owns_primary = false;
	view->snapshot = memtx_vector_snapshot_new(index);
	if (view->snapshot == NULL) {
		free(view);
		return NULL;
	}
	index_read_view_create(&view->base, &vtab, index->def);
	return &view->base;
}

int
memtx_vector_read_view_set_primary(struct index_read_view *base,
				   struct index *primary)
{
	struct vector_read_view *view = (struct vector_read_view *)base;
	view->primary = base->space->index_map[0];
	if (view->primary == NULL) {
		view->primary = index_create_read_view(primary);
		if (view->primary == NULL)
			return -1;
		view->owns_primary = true;
		view->primary->space = base->space;
	}
	return 0;
}

/** Count visible rows through the primary index; reject keyed counts. */
static ssize_t
memtx_vector_index_count(struct index *index, enum iterator_type type,
			 const char *key, uint32_t part_count)
{
	(void)key;
	if (type != ITER_ALL || part_count != 0) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index",
			 "count() with a key or an iterator other than ALL");
		return -1;
	}
	struct space *space = space_by_id(index->def->space_id);
	return index_count(space->index[0], ITER_ALL, NULL, 0);
}

static ssize_t
memtx_vector_index_size(struct index *base)
{
	return memtx_vector_index_count(base, ITER_ALL, NULL, 0);
}

/** Return the index quota charge across retained generations. */
static ssize_t
memtx_vector_index_bsize(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	return vector_snapshot_bytes(index) + index->common_memory.bytes +
		index->vector_memory.bytes + index->memory_owner->bytes +
		(index->transient_memory == NULL ? 0 :
		 index->transient_memory->bytes);
}

/** Reset cumulative work counters independently of the live graph state. */
static void
memtx_vector_index_reset_stat(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	index->stat = {};
}

/** Report current index-owned bytes and cumulative search counters. */
static void
memtx_vector_index_stat(struct index *base, struct info_handler *handler)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	struct space *space = space_by_id(base->def->space_id);
	ssize_t current = index_size(space->index[0]);
	/* Counting visible tuples can collect MVCC stories and bindings. */
	struct ann_backend_stats stats;
	index->ops->stat(index->backend, &stats);
	uint64_t live = current > 0 ? (uint64_t)current : 0;
	uint64_t retained = index->tuples.live_count > live ?
		index->tuples.live_count - live : 0;
	/* Each group borrows its coordinates from a memtx tuple. */
	uint64_t borrowed_vectors = (uint64_t)index->groups.live_count *
		index->dimension * sizeof(float);
	uint64_t lookup_bytes = stats.lookup_bytes +
		index->common_memory.bytes + index->vector_memory.bytes;
	uint64_t graph_bytes = stats.graph_bytes +
		index->memory_owner->bytes - stats.resident_bytes;
	uint64_t current_bytes = index->memory_owner->bytes +
		index->common_memory.bytes + index->vector_memory.bytes;
	uint64_t transient = index->transient_memory == NULL ? 0 :
		index->transient_memory->bytes;
	uint64_t read_views = vector_snapshot_bytes(index);
	uint64_t reserved = index->maintenance.reserved +
		(index->transient_memory == NULL ? 0 :
		 index->transient_memory->reserved);
	info_begin(handler);
	info_table_begin(handler, "config");
	info_append_int(handler, "dimension", index->dimension);
	info_append_str(handler, "distance",
			vector_distance_names[base->def->opts.vector_distance]);
	info_append_str(handler, "algorithm", "hnsw");
	info_append_str(handler, "scalar", "float32");
	info_append_str(handler, "numeric_contract", "f32_f64_v1");
	info_append_int(handler, "ef_search", base->def->opts.vector_ef_search);
	info_table_end(handler);
	info_table_begin(handler, "limits");
	info_append_int(handler, "dimension", MEMTX_VECTOR_MAX_DIMENSION);
	info_append_int(handler, "limit", 1024);
	info_append_int(handler, "ef_search", 8192);
	info_append_int(handler, "filter_values", 65536);
	info_append_double(handler, "timeout", 30);
	info_append_double(handler, "default_timeout", 1);
	info_append_int(handler, "work", 1ULL << 32);
	info_table_end(handler);
	info_table_begin(handler, "versions");
	info_append_int(handler, "live", live);
	info_append_int(handler, "retained", retained);
	info_append_int(handler, "retired", stats.retired);
	info_table_end(handler);
	info_table_begin(handler, "slots");
	info_append_int(handler, "capacity", stats.capacity);
	info_append_int(handler, "reusable", stats.reclaimable);
	info_append_int(handler, "embeddings", index->groups.live_count);
	info_append_int(handler, "embedding_peak", index->embedding_peak);
	uint64_t nodes;
	index->ops->reclaimable(index->backend, &nodes);
	info_append_int(handler, "nodes", nodes);
	info_append_int(handler, "node_limit", 2 * index->embedding_peak + 64);
	info_table_end(handler);
	info_table_begin(handler, "memory");
	info_append_int(handler, "graph", graph_bytes);
	info_append_int(handler, "vectors", 0);
	info_append_int(handler, "borrowed_vectors", borrowed_vectors);
	info_append_int(handler, "lookup", lookup_bytes);
	info_append_int(handler, "retained", 0);
	info_append_int(handler, "temporary_peak", index->temporary_peak);
	info_append_int(handler, "maintenance_reserved", reserved);
	info_append_int(handler, "transient", transient);
	info_append_int(handler, "read_views", read_views);
	info_append_int(handler, "total",
			current_bytes + transient + read_views);
	info_table_begin(handler, "generations");
	info_append_int(handler, "current", current_bytes);
	info_append_int(handler, "transient", transient);
	info_append_int(handler, "read_views", read_views);
	info_table_end(handler);
	info_table_end(handler);
	info_table_begin(handler, "search");
	info_append_int(handler, "requests", index->stat.search_requests);
	info_append_int(handler, "errors", index->stat.search_errors);
	info_append_int(handler, "timeouts", index->stat.search_timeouts);
	info_append_int(handler, "duration_ns", index->stat.search_duration_ns);
	info_append_int(handler, "visited_candidates",
			index->stat.visited_candidates);
	info_append_int(handler, "work", index->stat.search_work);
	info_append_int(handler, "filtered_candidates",
			index->stat.filtered_candidates);
	info_table_end(handler);
	info_table_begin(handler, "maintenance");
	info_append_int(handler, "rebuilds", index->stat.rebuilds);
	info_append_int(handler, "errors", index->stat.rebuild_errors);
	info_append_bool(handler, "running", index->transient_memory != NULL);
	info_append_int(handler, "admitted", index->builder_inserts);
	info_append_int(handler, "admission_limit",
			index->builder_insert_limit);
	info_table_end(handler);
	info_table_begin(handler, "hnsw");
	info_append_int(handler, "layers", stats.graph_layers);
	info_append_int(handler, "expanded_nodes", index->stat.expanded_nodes);
	info_append_int(handler, "restarts", index->stat.search_restarts);
	info_append_int(handler, "generation", index->generation);
	info_append_int(handler, "m", base->def->opts.vector_m);
	info_append_int(handler, "ef_construction",
			base->def->opts.vector_ef_construction);
	info_table_end(handler);
	info_end(handler);
}

/**
 * Release a binding after GC or statement undo. Undo already restored the
 * graph and must not attempt to reclaim a slot in the restored root.
 */
static void
vector_binding_remove(struct memtx_vector_index *index,
		      struct vector_binding *binding, bool reclaim_graph)
{
	struct vector_group *group = binding->group;
	struct tuple *tuple = binding->tuple;
	rlist_del_entry(binding, link);
	bool last = rlist_empty(&group->versions);
	if (!last || reclaim_graph)
		vector_binding_set_live(index, binding, false);
	ann_tuple_map_remove(&index->tuples, tuple);
	struct ann_memory memory = index->tuples.memory;
	memory.free(memory.ctx, binding, sizeof(*binding));
	tuple_unref(tuple);
	if (!last)
		return;
	if (reclaim_graph) {
		index->ops->reclaim(index->backend, group->label);
		if (index->builder != NULL)
			index->ops->reclaim(index->builder, group->label);
	}
	ann_tuple_map_release_label(&index->groups, group->label);
	ann_vector_unref(group->vector);
	memory.free(memory.ctx, group, sizeof(*group));
	if (reclaim_graph)
		vector_schedule_rebuild(index);
}

void
memtx_vector_index_gc_tuple(struct index *base, struct tuple *tuple)
{
	auto *index = (struct memtx_vector_index *)base;
	struct vector_binding *binding = vector_binding_find(index, tuple);
	if (binding != NULL)
		vector_binding_remove(index, binding, true);
}

void
memtx_vector_index_gc_retired_tuple(struct index *base, struct tuple *tuple)
{
	auto *index = (struct memtx_vector_index *)base;
	struct vector_binding *binding = vector_binding_find(index, tuple);
	if (binding != NULL && !binding->live)
		vector_binding_remove(index, binding, true);
}

static void
memtx_vector_index_destroy(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	assert(index->transient_memory == NULL && index->gc_fiber == NULL);
	ann_quota_memory_reserve(&index->maintenance, 0);
	index->ops->destroy(index->backend);
	for (uint32_t i = 0; i < index->tuples.count; ++i) {
		struct tuple *tuple = (struct tuple *)ann_tuple_map_get(
			&index->tuples, (uint64_t)i + 1);
		if (tuple == NULL)
			continue;
		struct vector_binding *binding =
			(struct vector_binding *)index->tuples.values[i];
		tuple_unref(tuple);
		struct ann_memory memory = index->tuples.memory;
		memory.free(memory.ctx, binding, sizeof(*binding));
	}
	for (uint32_t i = 0; i < index->groups.count; ++i) {
		struct vector_group *group = vector_group_get(index, i + 1);
		if (group == NULL)
			continue;
		ann_vector_unref(group->vector);
		struct ann_memory memory = index->groups.memory;
		memory.free(memory.ctx, group, sizeof(*group));
	}
	ann_tuple_map_destroy(&index->tuples);
	ann_tuple_map_destroy(&index->groups);
	assert(index->read_view_memory.blocks == 0);
	vector_generation_unref(index->memory_owner);
	assert(rlist_empty(&index->generations));
	assert(index->common_memory.blocks == 0);
	assert(index->vector_memory.blocks == 0);
	free(index);
}

/** Coordinate owners identify rows by primary key in searches and views. */
static bool
memtx_vector_index_depends_on_pk(struct index *)
{
	return true;
}

static const struct index_vtab memtx_vector_index_vtab_base = {
	/* .destroy = */ memtx_vector_index_destroy,
	/* .commit_create = */ generic_index_commit_create,
	/* .abort_create = */ generic_index_abort_create,
	/* .commit_modify = */ generic_index_commit_modify,
	/* .commit_drop = */ generic_index_commit_drop,
	/* .update_def = */ generic_index_update_def,
	/* .depends_on_pk = */ memtx_vector_index_depends_on_pk,
	/* .def_change_requires_rebuild = */
	memtx_index_def_change_requires_rebuild,
	/* .size = */ memtx_vector_index_size,
	/* .bsize = */ memtx_vector_index_bsize,
	/* .quantile = */ generic_index_quantile,
	/* .min = */ generic_index_min,
	/* .max = */ generic_index_max,
	/* .random = */ generic_index_random,
	/* .count = */ memtx_vector_index_count,
	/* .get = */ memtx_index_get,
	/* .create_iterator = */ memtx_vector_index_create_iterator,
	/* .create_iterator_with_offset = */
	memtx_vector_index_create_iterator_with_offset,
	/* .create_arrow_stream = */ generic_index_create_arrow_stream,
	/* .create_read_view = */ memtx_vector_read_view_new,
	/* .info = */ generic_index_info,
	/* .stat = */ memtx_vector_index_stat,
	/* .compact = */ generic_index_compact,
	/* .reset_stat = */ memtx_vector_index_reset_stat,
};

static const struct memtx_index_vtab memtx_vector_index_vtab = {
	/* .base = */ memtx_vector_index_vtab_base,
	/* .get_internal = */ memtx_vector_index_get_internal,
	/* .replace = */ memtx_vector_index_replace,
	/* .replace_entry = */ memtx_vector_index_replace_entry,
	/* .delete_entry = */ memtx_vector_index_delete_entry,
	/* .begin_build = */ generic_memtx_index_begin_build,
	/* .reserve = */ generic_memtx_index_reserve,
	/* .build_next = */ generic_memtx_index_build_next,
	/* .end_build = */ generic_memtx_index_end_build,
};

struct index *
memtx_vector_index_new(struct memtx_engine *memtx, struct index_def *def)
{
	assert(def->iid > 0);
	assert(def->key_def->part_count == 1);
	assert(def->key_def->parts[0].type == FIELD_TYPE_EMBEDDING);
	assert(!def->opts.is_unique);

	/* Checked by memtx_space_check_index_def(). */
	assert(def->opts.dimension >= 1 &&
	       def->opts.dimension <= MEMTX_VECTOR_MAX_DIMENSION);

	struct memtx_vector_index *index =
		(struct memtx_vector_index *)xcalloc(1, sizeof(*index));
	/* Default implementation for the HNSW algorithm. */
	index->ops = ann_backend_find("usearch");
	assert(index->ops != NULL);
	rlist_create(&index->generations);
	ann_quota_memory_create(&index->read_view_memory, &memtx->quota);
	ann_quota_memory_create(&index->maintenance, &memtx->quota);
	index->memory_owner = vector_generation_new(index, false);
	if (index->memory_owner == NULL) {
		free(index);
		return NULL;
	}
	index_create(&index->base, (struct engine *)memtx,
		     &memtx_vector_index_vtab.base, def);

	ann_quota_memory_create(&index->common_memory, &memtx->quota);
	ann_quota_memory_create(&index->vector_memory, &memtx->quota);
	struct ann_memory common = ann_quota_memory_bind(&index->common_memory);
	ann_tuple_map_create(&index->tuples, &common, true);
	ann_tuple_map_create(&index->groups, &common, false);
	enum ann_status status = vector_backend_new(index, index->memory_owner,
						    &index->backend);
	if (vector_index_diag(status, "init") != 0) {
		index_unref(&index->base);
		return NULL;
	}

	index->dimension = def->opts.dimension;
	index->generation = ++vector_generation_next;
	return &index->base;
}
