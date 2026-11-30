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
#include "small/region.h"
#include "space.h"
#include "space_cache.h"
#include "trivia/util.h"
#include "tuple.h"
#include "txn.h"

/** A memtx secondary index backed by one ANN graph. */
struct memtx_vector_index {
	/** Generic index interface. */
	struct index base;
	/** Number of scalar coordinates in each vector. */
	unsigned dimension;
	/** All backend allocations are charged to the memtx quota. */
	struct ann_quota_memory memory_owner;
	/** Tuple bindings and embedding groups. */
	struct ann_quota_memory common_memory;
	/** Coordinates owned by the index. */
	struct ann_quota_memory vector_memory;
	/** Group registry with reusable labels. */
	struct ann_tuple_map groups;
	/** Operations selected for the graph. */
	const struct ann_backend_ops *ops;
	/** Current ANN graph generation. */
	struct ann_backend *backend;
	/** Stable labels and retained tuple addresses. */
	struct ann_tuple_map tuples;
};

/** One immutable embedding shared by versions of the same primary key. */
struct vector_group {
	/** Versions retaining this embedding, including rollback versions. */
	struct rlist versions;
	/** Coordinates shared with tuple versions. */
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

/** Keep a group live while any of its bindings are visible. */
static void
vector_group_set_live(struct memtx_vector_index *index,
		      struct vector_group *group)
{
	index->ops->set_live(index->backend, group->label,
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
	if (tuple == NULL)
		return false;
	if (filter->fieldno == 0)
		return true;
	const char *field = tuple_field(tuple, filter->fieldno - 1);
	if (field == NULL || mp_typeof(*field) != MP_UINT)
		return false;
	uint64_t value = mp_decode_uint(&field);
	uint32_t lo = 0, hi = filter->value_count;
	while (lo < hi) {
		uint32_t mid = lo + (hi - lo) / 2;
		if (filter->values[mid] < value)
			lo = mid + 1;
		else
			hi = mid;
	}
	return lo < filter->value_count && filter->values[lo] == value;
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

/** Break equal-distance ties by primary key. */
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

/** Report the deadline that stopped the search or its visibility filter. */
static int
vector_search_diag(enum ann_status status,
		   const struct ann_search_control *control, uint64_t deadline)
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
	uint32_t count = 0;
	struct errinj *work_inj = NULL;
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
			return -1;
		}
		filter_ctx.value_count = mp_decode_array(&data);
		if (filter_ctx.value_count > 65536) {
			diag_set(IllegalParams, "VECTOR filter accepts at most "
				 "65536 values");
			return -1;
		}
		uint64_t *values = NULL;
		if (filter_ctx.value_count != 0) {
			values = region_alloc_array(region, uint64_t,
						    filter_ctx.value_count,
						    &size);
			if (values == NULL) {
				diag_set(OutOfMemory, size,
					 "region_alloc_array", "filter values");
				return -1;
			}
		}
		for (uint32_t i = 0; i < filter_ctx.value_count; ++i) {
			if ((i & 1023) == 0 &&
			    vector_index_check_deadline(deadline) != 0)
				return -1;
			if (data >= request->filter_end ||
			    mp_typeof(*data) != MP_UINT) {
				diag_set(IllegalParams, "VECTOR filter values "
					 "must be unsigned integers");
				return -1;
			}
			values[i] = mp_decode_uint(&data);
		}
		if (data != request->filter_end) {
			diag_set(IllegalParams, "Trailing data after VECTOR "
				 "filter");
			return -1;
		}
		if (filter_ctx.value_count > 1)
			qsort(values, filter_ctx.value_count, sizeof(*values),
			      vector_u64_compare);
		filter_ctx.values = values;
	}
	query = region_alloc_array(region, float, index->dimension, &size);
	if (query == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "query");
		return -1;
	}
	if (memtx_vector_decode_query(base->def, key, query) != 0)
		return -1;
	if (vector_index_check_deadline(deadline) != 0)
		return -1;
	if (box_check_slice() != 0)
		return -1;
	if (request->limit == 0 ||
	    (request->filter != NULL && filter_ctx.value_count == 0))
		return memtx_vector_validate_query(base->def, query);
	candidates = region_alloc_array(region, struct ann_candidate,
					request->limit, &size);
	if (candidates == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "candidates");
		return -1;
	}
	filter.accept = vector_index_filter;
	filter.ctx = &filter_ctx;
	control = vector_index_control();
	if (control.deadline_ns == 0 || deadline < control.deadline_ns)
		control.deadline_ns = deadline;
	work_inj = errinj(ERRINJ_VECTOR_WORK_LIMIT, ERRINJ_INT);
	if (work_inj != NULL && work_inj->iparam > 0)
		control.work_limit = work_inj->iparam;
	algorithm.expansion = request->ef_search != 0 ?
		request->ef_search : base->def->opts.vector_ef_search;
	algorithm.compare_equal = memtx_vector_compare_candidates;
	algorithm.compare_ctx = base->def->pk_def;
	opts.candidate_limit = request->limit;
	opts.query_dimension = index->dimension;
	opts.filter = &filter;
	opts.control = &control;
	opts.algorithm = &algorithm;
	status = index->ops->search(index->backend, query, &opts,
					candidates, &count);
	if (filter_ctx.status != ANN_OK)
		status = filter_ctx.status;
	if (status == ANN_INVALID &&
	    memtx_vector_validate_query(base->def, query) != 0)
		return -1;
	if (vector_search_diag(status, &control, deadline) != 0)
		return -1;
	memtx_tx_track_full_scan(txn, filter_ctx.space, base);
	for (uint32_t i = 0; i < count; ++i) {
		struct tuple *tuple = vector_visible_tuple(
			&filter_ctx, candidates[i].label);
		if (tuple == NULL) {
			assert(filter_ctx.status != ANN_OK);
			vector_search_diag(filter_ctx.status, &control,
					   deadline);
			return -1;
		}
		port_c_add_tuple(port, tuple);
		if (distances != NULL)
			distances[i] = candidates[i].distance;
	}
	return 0;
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
	/** Graph change held until the statement commits or rolls back. */
	struct ann_change *change;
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

/** Stage a tuple change in the active graph. */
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
			status = index->ops->prepare_shared(
				index->backend, group->label,
				group->vector, &result->change);
			if (status == ANN_OK)
				status = index->ops->apply(
					result->change, &control);
			if (status != ANN_OK)
				goto fail;
		}
	}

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
	index->ops->rollback(result->change);
	index->ops->finish(result->change);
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
	if (rollback)
		index->ops->rollback(result->change);
	index->ops->finish(result->change);
	if (rollback) {
		if (result->added != NULL)
			vector_binding_remove(index, result->added, false);
		if (result->old != NULL)
			vector_binding_set_live(index, result->old,
						result->old_live);
		if (result->existing != NULL)
			vector_binding_set_live(index, result->existing,
						result->existing_live);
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

/** Return bytes allocated for the graph, coordinates and tuple bindings. */
static ssize_t
memtx_vector_index_bsize(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	return index->common_memory.bytes + index->vector_memory.bytes +
		index->memory_owner.bytes;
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
	if (reclaim_graph)
		index->ops->reclaim(index->backend, group->label);
	ann_tuple_map_release_label(&index->groups, group->label);
	ann_vector_unref(group->vector);
	memory.free(memory.ctx, group, sizeof(*group));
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
	assert(index->memory_owner.blocks == 0);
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
	/* .create_read_view = */ generic_index_create_read_view,
	/* .info = */ generic_index_info,
	/* .stat = */ generic_index_stat,
	/* .compact = */ generic_index_compact,
	/* .reset_stat = */ generic_index_reset_stat,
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
	ann_quota_memory_create(&index->memory_owner, &memtx->quota);
	index_create(&index->base, (struct engine *)memtx,
		     &memtx_vector_index_vtab.base, def);

	ann_quota_memory_create(&index->common_memory, &memtx->quota);
	ann_quota_memory_create(&index->vector_memory, &memtx->quota);
	struct ann_memory common = ann_quota_memory_bind(&index->common_memory);
	ann_tuple_map_create(&index->tuples, &common, true);
	ann_tuple_map_create(&index->groups, &common, false);
	struct ann_memory memory = ann_quota_memory_bind(&index->memory_owner);
	struct ann_config config = {};
	config.dimension = def->opts.dimension;
	switch (def->opts.vector_distance) {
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
		def->opts.vector_m,
		def->opts.vector_ef_construction,
		def->opts.vector_ef_search,
	};
	config.algorithm = &algorithm;
	enum ann_status status = index->ops->create(&config, &memory,
						     &index->backend);
	if (vector_index_diag(status, "init") != 0) {
		index_unref(&index->base);
		return NULL;
	}

	index->dimension = def->opts.dimension;
	return &index->base;
}
