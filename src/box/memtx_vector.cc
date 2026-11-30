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
#include "mp_extension_types.h"
#include "small/rb.h"
#include "space.h"
#include "space_cache.h"
#include "trivia/util.h"
#include "tuple.h"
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
