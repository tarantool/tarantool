/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "memtx_vector.h"

#include <cmath>

#include "ann_memory.h"
#include "box.h"
#include "clock.h"
#include "errinj.h"
#include "error.h"
#include "fiber.h"
#include "index.h"
#include "iproto_constants.h"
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
#include "rmean.h"
#include "small/rb.h"
#include "small/region.h"
#include "space.h"
#include "space_cache.h"
#include "trivia/util.h"
#include "tuple.h"
#include "tuple_dictionary.h"
#include "txn.h"

struct vector_node;
using vector_nodes_t = rb_tree(struct vector_node);

/** A memtx secondary index backed by one ANN graph. */
struct memtx_vector_index {
	/** Generic index interface. */
	struct index base;
	/** Number of scalar coordinates in each vector. */
	unsigned dimension;
	/** All backend allocations are charged to the memtx quota. */
	struct ann_quota_memory memory_owner;
	/** Physical entries and coordinates owned by the index. */
	struct ann_quota_memory common_memory;
	/** Physical entries keyed by their current tuple address. */
	vector_nodes_t nodes;
	/** Operations selected for the graph. */
	const struct ann_backend_ops *ops;
	/** Current ANN graph generation. */
	struct ann_backend *backend;
};

/** One physical secondary entry; MVCC owns the version chain. */
struct vector_node {
	/** Lookup by the tuple currently stored in this entry. */
	rb_node(struct vector_node) link;
	/** First tuple in the ordinary memtx secondary-index story chain. */
	struct tuple *head;
	/** Immutable coordinates shared by all graph generations. */
	struct ann_vector *vector;
};

/** Snapshots read the immutable key and coordinates, never the live entry. */
struct vector_key {
	/** Reference-counted coordinates shared by graph generations. */
	struct ann_vector vector;
	/** Live entry, cleared before the entry is freed. */
	struct vector_node *entry;
	/** Owner of the memory charged for this key. */
	struct memtx_vector_index *index;
	/** Size of the allocation, including the key and coordinates. */
	size_t size;
	/** Immutable MsgPack primary key followed by packed coordinates. */
	char key[];
};

static struct vector_key *
vector_key_from_vector(const struct ann_vector *vector)
{
	return container_of(vector, struct vector_key, vector);
}

static int
vector_node_cmp(const struct vector_node *a, const struct vector_node *b)
{
	uintptr_t left = (uintptr_t)a->head, right = (uintptr_t)b->head;
	return (left > right) - (left < right);
}

rb_gen(MAYBE_UNUSED static inline, nodes_, vector_nodes_t, struct vector_node,
       link, vector_node_cmp);

static void
vector_key_free(struct ann_vector *vector)
{
	auto *key = vector_key_from_vector(vector);
	assert(key->entry == NULL);
	auto memory = ann_quota_memory_bind(&key->index->common_memory);
	memory.free(memory.ctx, key, key->size);
}

/** Update the address lookup when a new tuple replaces the head. */
static void
vector_set_head(struct memtx_vector_index *index, struct vector_node *node,
		struct tuple *tuple)
{
	nodes_remove(&index->nodes, node);
	node->head = tuple;
	nodes_insert(&index->nodes, node);
}

/** Request-local state shared by graph traversal and tuple lookups. */
struct vector_search {
	/** Shared work and time limits for search and result lookups. */
	struct ann_search_control control;
	/** Original request deadline for reporting timeout errors. */
	uint64_t deadline;
	/** Optional one-based unsigned field number. */
	uint32_t fieldno;
	/** Sorted membership set, owned by the fiber region. */
	const uint64_t *values;
	/** Number of membership values. */
	uint32_t value_count;
	/** Query coordinates in native byte order. */
	float *query;
	/** Ordered results, or NULL if the search can be skipped. */
	struct ann_candidate *candidates;
	/** HNSW search width and tie-breaking rules. */
	struct ann_hnsw_search_opts algorithm;
	/** Backend options for this search. */
	struct ann_search_opts opts;
};

/** Read context shared by the ANN candidate predicate. */
struct vector_index_filter_ctx {
	/** Index holding the candidate entry. */
	struct memtx_vector_index *index;
	/** Space needed for memtx version clarification. */
	struct space *space;
	/** Transaction whose visible version is selected. */
	struct txn *txn;
	/** Search budget and optional field filter. */
	struct vector_search search;
	/** First budget failure detected inside a predicate. */
	enum ann_status status;
};

/** Start at the physical entry, exactly as a regular secondary index does. */
static struct tuple *
vector_visible_tuple(struct vector_index_filter_ctx *filter,
		     const struct ann_vector *vector)
{
	auto *node = vector_key_from_vector(vector)->entry;
	if (node == NULL)
		return NULL;
	filter->status = ann_search_control_step(&filter->search.control);
	if (filter->status != ANN_OK)
		return NULL;
	return memtx_tx_tuple_clarify(filter->txn, filter->space,
				      &filter->index->base, node->head);
}

/** Check membership of an unsigned tuple field in the sorted filter. */
static bool
vector_filter_matches(const struct vector_search *search, const char *field)
{
	if (field == NULL || mp_typeof(*field) != MP_UINT)
		return false;
	uint64_t value = mp_decode_uint(&field);
	uint32_t lo = 0, hi = search->value_count;
	while (lo < hi) {
		uint32_t mid = lo + (hi - lo) / 2;
		if (search->values[mid] < value)
			lo = mid + 1;
		else
			hi = mid;
	}
	return lo < search->value_count && search->values[lo] == value;
}

/** Apply visibility and the optional unsigned-field predicate. */
static bool
vector_index_filter(uint64_t label, const struct ann_vector *vector, void *ctx)
{
	(void)label;
	struct vector_index_filter_ctx *filter =
		(struct vector_index_filter_ctx *)ctx;
	struct tuple *tuple = vector_visible_tuple(filter, vector);
	uint32_t fieldno = filter->search.fieldno;
	bool accepted = tuple != NULL;
	if (accepted && fieldno != 0) {
		const char *field = tuple_field(tuple, fieldno - 1);
		accepted = vector_filter_matches(&filter->search, field);
	}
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

/** Return the packed coordinates of an embedding of the given dimension. */
static const char *
vector_embedding_data(const char *data, uint32_t dimension)
{
	if (data == NULL || mp_typeof(*data) != MP_EXT)
		return NULL;
	uint32_t size;
	int8_t type;
	const char *bytes = mp_decode_ext(&data, &type, &size);
	if (type != MP_EMBEDDING || size != dimension * sizeof(float))
		return NULL;
	return bytes;
}

/** Use the same metric for query validation and graph search. */
static enum ann_metric
vector_metric(enum vector_index_distance_type distance)
{
	switch (distance) {
	case VECTOR_INDEX_DISTANCE_EUCLID:
		return ANN_L2;
	case VECTOR_INDEX_DISTANCE_COSINE:
		return ANN_COSINE;
	case VECTOR_INDEX_DISTANCE_INNER_PRODUCT:
		return ANN_IP;
	default:
		unreachable();
	}
}

/** Validate coordinates when the request can skip backend search entirely. */
static int
memtx_vector_validate_query(const struct index_def *def, const float *v)
{
	enum ann_metric metric = vector_metric(def->opts.vector_distance);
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
	auto *left = vector_key_from_vector(a->vector);
	auto *right = vector_key_from_vector(b->vector);
	const char *l = left->key, *r = right->key;
	uint32_t nl = mp_decode_array(&l), nr = mp_decode_array(&r);
	return key_compare(l, nl, HINT_NONE, r, nr, HINT_NONE,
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
			 const struct vector_search *search)
{
	if (status == ANN_TIMEOUT) {
		if (search->control.deadline_ns < search->deadline)
			diag_set(FiberSliceIsExceeded);
		else
			diag_set(ClientError, ER_TIMEOUT);
		return -1;
	}
	return vector_index_diag(status, "search");
}

/** Check the deadline and cancellation outside the graph traversal. */
static int
memtx_vector_search_poll(struct vector_search *search)
{
	enum ann_status status = ann_search_control_poll(&search->control);
	return memtx_vector_search_diag(status, search);
}

/** Resolve the filter in the searched space and validate the query key. */
static const char *
memtx_vector_search_key(struct vector_search *search, struct index_def *def,
			struct tuple_format *format,
			const struct field_def *fields,
			const struct memtx_vector_search_opts *opts)
{
	if (def->type != VECTOR) {
		diag_set(ClientError, ER_UNSUPPORTED,
			 tt_sprintf("%s index", index_type_strs[def->type]),
			 "vector_search()");
		return NULL;
	}
	if (opts->filter_field != NULL) {
		const char *name = opts->filter_field;
		uint32_t len = opts->filter_field_len;
		uint32_t hash = field_name_hash(name, len);
		uint32_t fieldno;
		if (tuple_fieldno_by_name(format->dict, name, len, hash,
					  &fieldno) != 0 ||
		    fields[fieldno].type != FIELD_TYPE_UNSIGNED) {
			diag_set(IllegalParams, "VECTOR filter field must "
				 "be an unsigned field");
			return NULL;
		}
		search->fieldno = fieldno + 1;
	}
	const char *key = opts->key;
	uint32_t part_count = mp_decode_array(&key);
	if (part_count != 1) {
		diag_set(ClientError, ER_EXACT_MATCH, 1, part_count);
		return NULL;
	}
	return key;
}

/** Validate the arguments passed by the Lua bindings. */
static int
memtx_vector_search_check_opts(const struct memtx_vector_search_opts *request)
{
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
	if ((request->filter == NULL) != (request->filter_field == NULL)) {
		diag_set(IllegalParams, "VECTOR filter requires field and "
			 "values");
		return -1;
	}
	return 0;
}

/** Decode the query and filter before allocating the result buffer. */
static int
memtx_vector_search_prepare(struct vector_search *search,
			    const struct index_def *def, const char *key,
			    const struct memtx_vector_search_opts *request,
			    uint64_t started)
{
	struct region *region = &fiber()->gc;
	size_t size;
	search->deadline = started + (uint64_t)(request->timeout * 1e9);
	search->control = memtx_vector_search_control(search->deadline);
	if (request->filter != NULL) {
		const char *data = request->filter;
		search->value_count = mp_decode_array(&data);
		if (search->value_count > 65536) {
			diag_set(IllegalParams, "VECTOR filter accepts at most "
				 "65536 values");
			return -1;
		}
		uint64_t *values = NULL;
		if (search->value_count != 0) {
			values = region_alloc_array(region, uint64_t,
						    search->value_count,
						    &size);
			if (values == NULL) {
				diag_set(OutOfMemory, size,
					 "region_alloc_array", "filter values");
				return -1;
			}
		}
		for (uint32_t i = 0; i < search->value_count; ++i) {
			if ((i & 1023) == 0 &&
			    memtx_vector_search_poll(search) != 0)
				return -1;
			if (mp_typeof(*data) != MP_UINT) {
				diag_set(IllegalParams, "VECTOR filter values "
					 "must be unsigned integers");
				return -1;
			}
			values[i] = mp_decode_uint(&data);
		}
		if (search->value_count > 1)
			qsort(values, search->value_count, sizeof(*values),
			      vector_u64_compare);
		search->values = values;
	}
	uint32_t dimension = def->opts.dimension;
	const char *bytes = vector_embedding_data(key, dimension);
	if (bytes == NULL) {
		diag_set(IllegalParams, "VECTOR query must contain %u finite "
			 "float32 coordinates", dimension);
		return -1;
	}
	search->query = region_alloc_array(region, float, dimension, &size);
	if (search->query == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "query");
		return -1;
	}
	for (uint32_t i = 0; i < dimension; ++i)
		search->query[i] = embedding_f32le_load(bytes, i);
	if (memtx_vector_search_poll(search) != 0)
		return -1;
	if (request->limit == 0 ||
	    (request->filter != NULL && search->value_count == 0))
		return memtx_vector_validate_query(def, search->query);
	search->candidates = region_alloc_array(region, struct ann_candidate,
						request->limit, &size);
	if (search->candidates == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_array", "candidates");
		return -1;
	}
	search->algorithm.expansion = request->ef_search != 0 ?
		request->ef_search : def->opts.vector_ef_search;
	search->algorithm.compare_equal = memtx_vector_compare_candidates;
	search->algorithm.compare_ctx = def->pk_def;
	search->opts.candidate_limit = request->limit;
	search->opts.query_dimension = dimension;
	search->opts.control = &search->control;
	search->opts.algorithm = &search->algorithm;
	return 0;
}

/** ANN ranks candidates by squared Euclidean distance. */
static inline double
vector_result_distance(const struct index_def *def, double distance)
{
	if (def->opts.vector_distance == VECTOR_INDEX_DISTANCE_EUCLID)
		return std::sqrt(distance);
	return distance;
}

/** Materialize visible tuples and optionally their distances. */
static int
memtx_vector_index_search(struct vector_index_filter_ctx *ctx, const char *key,
			  const struct memtx_vector_search_opts *request,
			  struct port *port, double *distances)
{
	struct memtx_vector_index *index = ctx->index;
	struct index *base = &index->base;
	if (memtx_vector_search_check_opts(request) != 0)
		return -1;
	uint64_t started = vector_index_now_ns(NULL);
	RegionGuard region_guard(&fiber()->gc);
	struct vector_search *search = &ctx->search;
	struct ann_filter filter = {vector_index_filter, ctx};
	enum ann_status status;
	uint32_t count = 0;
	if (memtx_vector_search_prepare(search, base->def, key, request,
					started) != 0)
		return -1;
	if (box_check_slice() != 0)
		return -1;
	if (search->candidates == NULL)
		return 0;
	search->opts.filter = &filter;
	status = index->ops->search(index->backend, search->query,
				    &search->opts, search->candidates, &count);
	if (ctx->status != ANN_OK)
		status = ctx->status;
	if (status == ANN_INVALID &&
	    memtx_vector_validate_query(base->def, search->query) != 0)
		return -1;
	if (memtx_vector_search_diag(status, search) != 0)
		return -1;
	/* A new graph entry may enter the result of a neighbor search. */
	memtx_tx_track_full_scan(ctx->txn, ctx->space, base);
	for (uint32_t i = 0; i < count; ++i) {
		struct tuple *tuple = vector_visible_tuple(
			ctx, search->candidates[i].vector);
		if (tuple == NULL) {
			assert(ctx->status != ANN_OK);
			memtx_vector_search_diag(ctx->status, search);
			return -1;
		}
		port_c_add_tuple(port, tuple);
		if (distances != NULL)
			distances[i] = vector_result_distance(
				base->def, search->candidates[i].distance);
	}
	/* The last candidate may have a long MVCC chain. */
	return memtx_vector_search_poll(search);
}

int
memtx_vector_search(uint32_t space_id, uint32_t index_id,
		    const struct memtx_vector_search_opts *opts,
		    struct port *port, double *distances)
{
	rmean_collect(rmean_box, IPROTO_SELECT, 1);
	struct space *space = space_cache_find(space_id);
	if (space == NULL || access_check_space(space, PRIV_R) != 0)
		return -1;
	struct index *index = index_find(space, index_id);
	if (index == NULL)
		return -1;
	struct vector_index_filter_ctx ctx = {};
	const char *key = memtx_vector_search_key(&ctx.search, index->def,
						  space->format,
						  space->def->fields, opts);
	if (key == NULL)
		return -1;
	box_run_on_select(space, index, ITER_NEIGHBOR, opts->key);
	struct txn_ro_savepoint svp;
	if (txn_begin_ro_stmt(space, &ctx.txn, &svp) != 0)
		return -1;
	ctx.space = space;
	ctx.index = (struct memtx_vector_index *)index;
	struct index_weak_ref ref;
	index_weak_ref_create(&ref, index);
	index_ref(index);
	struct port result;
	port_c_create(&result);
	int rc = memtx_vector_index_search(&ctx, key, opts, &result,
					   distances);
	if (rc == 0) {
		const struct port_c_entry *entry = port_get_c_entries(&result);
		while (entry != NULL) {
			rc = box_check_slice();
			if (rc != 0)
				break;
			/* Tuple preparation may replace the space. */
			space = index_weak_ref_get_space(&ref);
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
	txn_end_ro_stmt(ctx.txn, &svp);
	return rc;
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

static struct vector_node *
vector_node_find(struct memtx_vector_index *index, struct tuple *tuple)
{
	struct vector_node probe = {};
	probe.head = tuple;
	return nodes_search(&index->nodes, &probe);
}

/**
 * Only the tuple just displaced from the primary index can share its
 * node with the new version. Older versions may still serve MVCC readers.
 */
static int
memtx_vector_index_replace_entry_impl(struct index *base,
				      struct tuple *old_tuple,
				      struct memtx_index_entry entry,
				      enum dup_replace_mode mode,
				      struct memtx_index_entry *replaced,
				      struct memtx_index_entry *successor,
				      bool restoring)
{
	auto *index = (struct memtx_vector_index *)base;
	const char *coords = vector_tuple_data(base->def, entry.tuple);
	if (coords == NULL)
		return -1;
	size_t coord_size = index->dimension * sizeof(float);
	auto *node = vector_node_find(index, entry.tuple);
	if (node == NULL && old_tuple != NULL) {
		node = vector_node_find(index, old_tuple);
		if (node != NULL &&
		    (memcmp(node->vector->data, coords, coord_size) != 0 ||
		     tuple_compare(old_tuple, HINT_NONE, entry.tuple, HINT_NONE,
				   base->def->pk_def) != 0))
			node = NULL;
	}
	struct tuple *old = node == NULL ? NULL : node->head;
	if (old != entry.tuple &&
	    index_check_dup(base, old_tuple, entry.tuple, old, mode) != 0)
		return -1;
	*successor = memtx_index_entry_null;
	*replaced = {old, HINT_NONE};
	if (node != NULL) {
		if (old == entry.tuple)
			return 0;
		tuple_ref(entry.tuple);
		vector_set_head(index, node, entry.tuple);
		tuple_unref(old);
		return 0;
	}
	uint32_t key_size;
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	const char *pk = tuple_extract_key(entry.tuple, base->def->pk_def,
					   MULTIKEY_NONE, &key_size);
	if (pk == NULL) {
		region_truncate(region, svp);
		return -1;
	}
	size_t size = sizeof(struct vector_key) + key_size + coord_size;
	auto memory = ann_quota_memory_bind(&index->common_memory);
	node = (struct vector_node *)memory.alloc(memory.ctx, sizeof(*node));
	auto *key = (struct vector_key *)memory.alloc(memory.ctx, size);
	if (node == NULL || key == NULL) {
		if (node != NULL)
			memory.free(memory.ctx, node, sizeof(*node));
		if (key != NULL)
			memory.free(memory.ctx, key, size);
		region_truncate(region, svp);
		return vector_index_diag(ANN_OUT_OF_MEMORY, "physical key");
	}
	key->index = index;
	key->size = size;
	key->entry = NULL;
	memcpy(key->key, pk, key_size);
	region_truncate(region, svp);
	memcpy(key->key + key_size, coords, coord_size);
	ann_vector_create(&key->vector, key->key + key_size, index->dimension,
			  vector_key_free);
	node->vector = &key->vector;
	struct ann_search_control control = vector_index_control();
	struct ann_change *change = NULL;
	enum ann_status status = index->ops->prepare_shared(
		index->backend, (uintptr_t)node->vector, node->vector, &change);
	if (status == ANN_OK)
		status = index->ops->apply(change, restoring ? NULL : &control);
	if (status != ANN_OK)
		index->ops->rollback(change);
	index->ops->finish(change);
	if (status != ANN_OK) {
		ann_vector_unref(node->vector);
		memory.free(memory.ctx, node, sizeof(*node));
		if (status == ANN_INVALID && base->def->opts.vector_distance ==
		    VECTOR_INDEX_DISTANCE_COSINE && ann_vector_validate_le(
			coords, index->dimension, ANN_COSINE) != ANN_OK) {
			diag_set(IllegalParams, "Cosine distance requires a "
				 "finite, nonzero vector");
			return -1;
		}
		return vector_index_diag(status, "replace");
	}
	key->entry = node;
	node->head = entry.tuple;
	tuple_ref(node->head);
	nodes_insert(&index->nodes, node);
	return 0;
}

/**
 * A partial rollback swaps the arguments of replace before memtx sets
 * TXN_STMT_ROLLBACK (gh-13503). When undoing a delete, old_tuple and
 * stmt->new_tuple are both NULL.
 */
static bool
vector_is_rollback(struct index *base, struct txn_stmt *stmt,
		   struct tuple *old_tuple, struct tuple *new_tuple)
{
	if (stmt->new_tuple == old_tuple)
		return true;
	if (stmt->new_tuple == new_tuple || stmt->new_tuple == NULL ||
	    old_tuple == NULL)
		return false;
	/*
	 * Compression can change the tuple address. Only a change of
	 * coordinates requires a physical reinsert.
	 */
	const char *a = vector_tuple_data(base->def, stmt->new_tuple);
	const char *b = vector_tuple_data(base->def, new_tuple);
	return a != NULL && b != NULL &&
	       memcmp(a, b, base->def->opts.dimension * sizeof(float)) != 0;
}

/** A failed physical reinsert leaves the graph inconsistent with the space. */
static int
memtx_vector_index_replace_entry(struct index *base, struct tuple *old_tuple,
				 struct memtx_index_entry entry,
				 enum dup_replace_mode mode,
				 struct memtx_index_entry *replaced,
				 struct memtx_index_entry *successor)
{
	struct txn *txn = in_txn();
	bool restoring = txn != NULL && txn_has_flag(txn, TXN_STMT_ROLLBACK);
	struct txn_stmt *stmt = txn == NULL || restoring ? NULL :
				txn_current_stmt(txn);
	bool is_dml = stmt != NULL && stmt->space != NULL &&
		      space_index(stmt->space, base->def->iid) == base;
	if (is_dml && mode == DUP_INSERT)
		restoring = vector_is_rollback(base, stmt, old_tuple,
					       entry.tuple);
	int rc = memtx_vector_index_replace_entry_impl(base, old_tuple, entry,
						       mode, replaced,
						       successor, restoring);
	if (rc != 0 && restoring) {
		diag_log();
		panic("failed to roll back index '%s' in space '%s'",
		      base->def->name, base->def->space_name);
	}
	if (rc != 0 && is_dml)
		txn_set_flags(txn, TXN_STMT_ROLLBACK);
	return rc;
}

/** Release the entry while pinned roots retain the immutable key. */
static void
vector_node_drop(struct vector_node *node)
{
	auto *key = vector_key_from_vector(node->vector);
	auto memory = ann_quota_memory_bind(&key->index->common_memory);
	key->entry = NULL;
	tuple_unref(node->head);
	ann_vector_unref(node->vector);
	memory.free(memory.ctx, node, sizeof(*node));
}

/** Remove one physical entry selected by the transaction manager. */
static int
memtx_vector_index_delete_entry(struct index *base,
				struct memtx_index_entry entry,
				struct memtx_index_entry *removed)
{
	auto *index = (struct memtx_vector_index *)base;
	auto *node = vector_node_find(index, entry.tuple);
	*removed = memtx_index_entry_null;
	if (node == NULL)
		return 0;
	auto id = (uintptr_t)node->vector;
	index->ops->reclaim(index->backend, id);
	*removed = entry;
	nodes_remove(&index->nodes, node);
	vector_node_drop(node);
	return 0;
}

/** Return bytes allocated for the graph, coordinates and physical entries. */
static ssize_t
memtx_vector_index_bsize(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	return index->common_memory.bytes + index->memory_owner.bytes;
}

static void
memtx_vector_index_destroy(struct index *base)
{
	struct memtx_vector_index *index = (struct memtx_vector_index *)base;
	index->ops->destroy(index->backend);
	while (auto *node = nodes_first(&index->nodes)) {
		nodes_remove(&index->nodes, node);
		vector_node_drop(node);
	}
	assert(index->memory_owner.blocks == 0);
	assert(index->common_memory.blocks == 0);
	free(index);
}

/** Coordinate owners identify rows by primary key in searches and views. */
static bool
memtx_vector_index_depends_on_pk(struct index *)
{
	return true;
}

/** Search width is read from the definition on each query. */
static bool
memtx_vector_index_def_change_requires_rebuild(struct index *index,
					       const struct index_def *new_def)
{
	if (memtx_index_def_change_requires_rebuild(index, new_def))
		return true;
	const struct index_opts *old = &index->def->opts;
	const struct index_opts *opts = &new_def->opts;
	return old->dimension != opts->dimension ||
	       old->vector_distance != opts->vector_distance ||
	       old->vector_connectivity != opts->vector_connectivity ||
	       old->vector_ef_construction != opts->vector_ef_construction;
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
	memtx_vector_index_def_change_requires_rebuild,
	/* .size = */ generic_index_size,
	/* .bsize = */ memtx_vector_index_bsize,
	/* .quantile = */ generic_index_quantile,
	/* .min = */ generic_index_min,
	/* .max = */ generic_index_max,
	/* .random = */ generic_index_random,
	/* .count = */ generic_index_count,
	/* .get = */ generic_index_get,
	/* .create_iterator = */ generic_index_create_iterator,
	/* .create_iterator_with_offset = */
	generic_index_create_iterator_with_offset,
	/* .create_arrow_stream = */ generic_index_create_arrow_stream,
	/* .create_read_view = */ generic_index_create_read_view,
	/* .info = */ generic_index_info,
	/* .stat = */ generic_index_stat,
	/* .compact = */ generic_index_compact,
	/* .reset_stat = */ generic_index_reset_stat,
};

static const struct memtx_index_vtab memtx_vector_index_vtab = {
	/* .base = */ memtx_vector_index_vtab_base,
	/* .get_internal = */ generic_memtx_index_get_internal,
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
	nodes_new(&index->nodes);
	struct ann_memory memory = ann_quota_memory_bind(&index->memory_owner);
	struct ann_config config = {};
	config.dimension = def->opts.dimension;
	config.metric = vector_metric(def->opts.vector_distance);
	struct ann_hnsw_config algorithm = {
		def->opts.vector_connectivity,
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
