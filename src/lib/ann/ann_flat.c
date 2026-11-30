/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_backend.h"
#include "ann_numeric.h"
#include "ann_vector.h"

#include <assert.h>
#include <string.h>

/** One stored version. */
struct ann_flat_entry {
	/** Opaque label supplied by the caller. */
	uint64_t label;
	/** Coordinate owner retained until this entry is released. */
	struct ann_vector *vector;
};

/** Prepared insert with enough state for allocation-free undo. */
struct ann_change {
	/** Owning backend, or NULL while the record is idle. */
	struct ann_backend *backend;
	/** Target label. */
	uint64_t label;
	/** Coordinate reference transferred to an entry on apply. */
	struct ann_vector *vector;
	/** True after a successful application. */
	bool applied;
	/** Undo has consumed the change; it cannot be applied again. */
	bool rolled_back;
};

/** Flat backend instance. */
struct ann_backend {
	/** Immutable vector configuration. */
	struct ann_config config;
	/** Copied allocator callbacks and their owner. */
	struct ann_memory memory;
	/** Array of retained versions. */
	struct ann_flat_entry *entries;
	/** Number of occupied entries. */
	uint32_t count;
	/** Number of allocated entry slots. */
	uint32_t capacity;
	/** Pending insertion, if any. */
	struct ann_change pending;
};

static enum ann_status
ann_flat_create(const struct ann_config *config,
		const struct ann_memory *memory, struct ann_backend **out)
{
	if (out == NULL)
		return ANN_INVALID;
	*out = NULL;
	if (config == NULL || memory == NULL ||
	    memory->alloc == NULL || memory->free == NULL ||
	    config->algorithm != NULL ||
	    config->dimension == 0 ||
	    ((size_t)config->dimension * sizeof(float)) / sizeof(float) !=
		config->dimension ||
	    (unsigned)config->metric > ANN_IP)
		return ANN_INVALID;
	struct ann_backend *backend =
		memory->alloc(memory->ctx, sizeof(*backend));
	if (backend == NULL)
		return ANN_OUT_OF_MEMORY;
	memset(backend, 0, sizeof(*backend));
	backend->config = *config;
	backend->memory = *memory;
	*out = backend;
	return ANN_OK;
}

/** Release an undo record after its decision. */
static void
ann_flat_finish(struct ann_change *change)
{
	if (change == NULL)
		return;
	ann_vector_unref(change->vector);
	*change = (struct ann_change){0};
}

/** Release the slot array without touching its coordinate references. */
static void
ann_flat_free_entries(struct ann_backend *backend)
{
	if (backend->entries == NULL)
		return;
	size_t size = backend->capacity * sizeof(*backend->entries);
	backend->memory.free(backend->memory.ctx, backend->entries, size);
}

static void
ann_flat_destroy(struct ann_backend *backend)
{
	if (backend == NULL)
		return;
	ann_flat_finish(&backend->pending);
	for (uint32_t i = 0; i < backend->count; ++i)
		ann_vector_unref(backend->entries[i].vector);
	ann_flat_free_entries(backend);
	backend->memory.free(backend->memory.ctx, backend, sizeof(*backend));
}

/** Grow the entry array without changing any stored labels. */
static enum ann_status
ann_flat_reserve(struct ann_backend *backend, uint32_t capacity)
{
	if (backend == NULL)
		return ANN_INVALID;
	if (backend->pending.backend != NULL)
		return ANN_BUSY;
	if (capacity <= backend->capacity)
		return ANN_OK;
	size_t size = (size_t)capacity * sizeof(*backend->entries);
	if (size / sizeof(*backend->entries) != capacity)
		return ANN_INVALID;
	struct ann_flat_entry *entries =
		backend->memory.alloc(backend->memory.ctx, size);
	if (entries == NULL)
		return ANN_OUT_OF_MEMORY;
	if (backend->count != 0)
		memcpy(entries, backend->entries,
		       (size_t)backend->count * sizeof(*entries));
	ann_flat_free_entries(backend);
	backend->entries = entries;
	backend->capacity = capacity;
	return ANN_OK;
}

/** Return the physical slot of a label. */
static int64_t
ann_flat_find(const struct ann_backend *backend, uint64_t label)
{
	for (uint32_t i = 0; i < backend->count; ++i) {
		if (backend->entries[i].label == label)
			return i;
	}
	return -1;
}

/** Stage coordinates and keep the current entries readable. */
static enum ann_status
ann_flat_prepare_shared(struct ann_backend *backend, uint64_t label,
			struct ann_vector *vector, struct ann_change **out)
{
	if (out == NULL)
		return ANN_INVALID;
	*out = NULL;
	if (backend == NULL || vector == NULL)
		return ANN_INVALID;
	if (backend->pending.backend != NULL)
		return ANN_BUSY;
	if (vector->dimension != backend->config.dimension)
		return ANN_INVALID;
	if (ann_flat_find(backend, label) >= 0)
		return ANN_EXISTS;
	if (ann_vector_validate_le(vector->data, vector->dimension,
				   backend->config.metric) != ANN_OK)
		return ANN_INVALID;
	if (backend->count == UINT32_MAX)
		return ANN_INVALID;
	if (backend->count == backend->capacity) {
		uint32_t next = backend->capacity == 0 ? 4 :
			backend->capacity > UINT32_MAX / 2 ?
			UINT32_MAX : backend->capacity * 2;
		enum ann_status status =
			ann_flat_reserve(backend, next);
		if (status != ANN_OK)
			return status;
	}
	ann_vector_ref(vector);
	backend->pending.backend = backend;
	backend->pending.label = label;
	backend->pending.vector = vector;
	*out = &backend->pending;
	return ANN_OK;
}

static bool
ann_flat_contains(const struct ann_backend *backend, uint64_t label)
{
	return backend != NULL && ann_flat_find(backend, label) >= 0;
}

static uint64_t
ann_flat_reclaimable(const struct ann_backend *backend, uint64_t *size)
{
	*size = backend->count;
	return 0;
}

/** Publish the staged record while keeping its undo state. */
static enum ann_status
ann_flat_apply(struct ann_change *change,
	       struct ann_search_control *control)
{
	if (change == NULL || change->backend == NULL ||
	    change->applied || change->rolled_back)
		return ANN_INVALID;
	if (control != NULL) {
		enum ann_status status = ann_search_control_poll(control);
		if (status != ANN_OK)
			return status;
	}
	struct ann_backend *backend = change->backend;
	struct ann_flat_entry *entry =
		&backend->entries[backend->count++];
	entry->label = change->label;
	entry->vector = change->vector;
	change->vector = NULL;
	change->applied = true;
	return ANN_OK;
}

/** Close the gap with the last entry. */
static void
ann_flat_remove_at(struct ann_backend *backend, uint32_t slot)
{
	assert(slot < backend->count);
	struct ann_vector *vector = backend->entries[slot].vector;
	backend->entries[slot] = backend->entries[--backend->count];
	ann_vector_unref(vector);
}

/** Undo publication without allocating or reclaiming other rows. */
static void
ann_flat_rollback(struct ann_change *change)
{
	if (change == NULL || change->rolled_back)
		return;
	change->rolled_back = true;
	if (!change->applied)
		return;
	struct ann_backend *backend = change->backend;
	ann_flat_remove_at(backend, backend->count - 1);
	change->applied = false;
}

/** Release an entry and close the gap in storage. */
static enum ann_status
ann_flat_reclaim(struct ann_backend *backend, uint64_t label)
{
	if (backend == NULL)
		return ANN_INVALID;
	if (backend->pending.backend != NULL)
		return ANN_BUSY;
	int64_t slot = ann_flat_find(backend, label);
	if (slot < 0)
		return ANN_NOT_FOUND;
	ann_flat_remove_at(backend, (uint32_t)slot);
	return ANN_OK;
}

static bool
ann_candidate_before(const struct ann_candidate *left,
		     const struct ann_candidate *right)
{
	return left->distance < right->distance ||
	       (left->distance == right->distance &&
		left->label < right->label);
}

/**
 * Replace the farthest candidate at the root of a max-heap. A uint32_t
 * candidate limit bounds each sift to at most 31 levels.
 */
static void
ann_flat_sift_down(struct ann_candidate *heap, uint32_t count,
		   struct ann_candidate candidate)
{
	uint32_t pos = 0;
	while (pos < count / 2) {
		uint32_t child = pos * 2 + 1;
		if (child + 1 < count &&
		    ann_candidate_before(&heap[child], &heap[child + 1]))
			++child;
		if (!ann_candidate_before(&candidate, &heap[child]))
			break;
		heap[pos] = heap[child];
		pos = child;
	}
	heap[pos] = candidate;
}

/** Keep the nearest eligible rows from a complete scan. */
static enum ann_status
ann_flat_search(struct ann_backend *backend, const float *query,
		const struct ann_search_opts *opts,
		struct ann_candidate *out, uint32_t *out_count)
{
	if (out_count != NULL)
		*out_count = 0;
	if (opts != NULL && opts->stats != NULL)
		memset(opts->stats, 0, sizeof(*opts->stats));
	if (backend == NULL || query == NULL || opts == NULL ||
	    out_count == NULL || opts->control == NULL ||
	    opts->query_dimension != backend->config.dimension ||
	    (opts->candidate_limit != 0 && out == NULL) ||
	    (opts->filter != NULL && opts->filter->accept == NULL) ||
	    opts->algorithm != NULL)
		return ANN_INVALID;
	enum ann_status status = ann_query_validate(
		query, backend->config.dimension, backend->config.metric,
		opts->control);
	if (status != ANN_OK)
		return status;
	if (opts->candidate_limit == 0 || backend->count == 0)
		return ANN_OK;
	uint32_t count = 0;
	for (uint32_t i = 0; i < backend->count; ++i) {
		status = ann_search_control_step(opts->control);
		if (status != ANN_OK)
			return status;
		const struct ann_flat_entry *entry = &backend->entries[i];
		if (opts->filter != NULL &&
		    !opts->filter->accept(entry->label, entry->vector,
					  opts->filter->ctx))
			continue;
		double distance;
		status = ann_distance_raw(
			query, false, entry->vector->data, true,
			backend->config.dimension, backend->config.metric,
			opts->control, &distance);
		if (status != ANN_OK)
			return status;
		if (opts->stats != NULL)
			++opts->stats->computed_distances;
		struct ann_candidate candidate = {
			entry->label, distance, entry->vector,
		};
		if (count == opts->candidate_limit) {
			if (ann_candidate_before(&candidate, &out[0]))
				ann_flat_sift_down(out, count, candidate);
			continue;
		}
		uint32_t pos = count++;
		while (pos > 0) {
			uint32_t parent = (pos - 1) / 2;
			if (!ann_candidate_before(&out[parent], &candidate))
				break;
			out[pos] = out[parent];
			pos = parent;
		}
		out[pos] = candidate;
	}
	/* Pop the farthest into the tail to publish nearest-first order. */
	for (uint32_t n = count; n > 1; --n) {
		status = ann_search_control_poll(opts->control);
		if (status != ANN_OK)
			return status;
		struct ann_candidate last = out[n - 1];
		out[n - 1] = out[0];
		ann_flat_sift_down(out, n - 1, last);
	}
	status = ann_search_control_poll(opts->control);
	if (status != ANN_OK)
		return status;
	*out_count = count;
	return ANN_OK;
}

/** Shared coordinates are charged to their original owner. */
static void
ann_flat_stat(const struct ann_backend *backend, struct ann_backend_stats *out)
{
	memset(out, 0, sizeof(*out));
	out->capacity = backend->capacity;
	out->lookup_bytes = (uint64_t)backend->capacity *
			    sizeof(*backend->entries);
	out->live = backend->count;
}

/** Flat operations registered for the internal reference backend. */
const struct ann_backend_ops ann_flat_ops = {
	.name = "flat",
	.create = ann_flat_create,
	.destroy = ann_flat_destroy,
	.reserve = ann_flat_reserve,
	.prepare_shared = ann_flat_prepare_shared,
	.contains = ann_flat_contains,
	.reclaimable = ann_flat_reclaimable,
	.apply = ann_flat_apply,
	.rollback = ann_flat_rollback,
	.finish = ann_flat_finish,
	.reclaim = ann_flat_reclaim,
	.search = ann_flat_search,
	.stat = ann_flat_stat,
};
