/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_usearch.h"
#include "ann_numeric.h"
#include "ann_vector.h"
#include "ann_hnsw.h"
#include "transactional_ram_index.hpp"

#include <usearch/utilities/types.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cstring>
#include <memory>
#include <new>
#include <optional>
#include <utility>

namespace usearch = unum::usearch::basic;
using usearch::status_t;
using unum::usearch::utilities::mix_bits;

/** Rebindable allocator for USearch's non-throwing allocation interface. */
template<class T>
struct AnnUsearchAllocator {
	using value_type = T;

	/** All graph pages retain the same allocator across snapshots. */
	struct ann_memory memory;
	/** Charged payload bytes, or NULL for request-local scratch. */
	uint64_t *retained;

	AnnUsearchAllocator(struct ann_memory memory, uint64_t *retained)
		noexcept : memory(memory), retained(retained) {}

	template<class U>
	AnnUsearchAllocator(const AnnUsearchAllocator<U> &other) noexcept
		: memory(other.memory), retained(other.retained) {}

	/** Charge retained graph allocations to the owning generation. */
	T *
	allocate(size_t count) noexcept
	{
		static_assert(alignof(T) <= alignof(max_align_t));
		if (count == 0 || count > SIZE_MAX / sizeof(T))
			return nullptr;
		size_t bytes = count * sizeof(T);
		void *ptr = memory.alloc(memory.ctx, bytes);
		if (ptr != nullptr && retained != nullptr)
			*retained += bytes;
		return static_cast<T *>(ptr);
	}

	/** Release a charge with the same allocator as the allocation. */
	void
	deallocate(T *ptr, size_t count) noexcept
	{
		size_t bytes = count * sizeof(T);
		if (retained != nullptr)
			*retained -= bytes;
		memory.free(memory.ctx, ptr, bytes);
	}

	template<class U>
	bool
	operator==(const AnnUsearchAllocator<U> &other) const noexcept
	{
		return memory.ctx == other.memory.ctx &&
		       memory.alloc == other.memory.alloc &&
		       memory.free == other.memory.free &&
		       retained == other.retained;
	}
};

/** USearch retains one owner per payload even when it copies graph links. */
struct AnnUsearchValue {
	/** Coordinates immutable for the lifetime of the graph entry. */
	struct ann_vector *vector = nullptr;
	/** Coordinate address kept alive by vector. */
	const void *data = nullptr;
	/** Last snapshot that can admit this payload after GC. */
	mutable std::atomic<uint64_t> last_visible{UINT64_MAX};

	AnnUsearchValue() noexcept = default;
	explicit AnnUsearchValue(struct ann_vector *vector) noexcept
		: vector(vector), data(ann_vector_data(vector))
	{
		ann_vector_ref(vector);
	}

	AnnUsearchValue &
	operator=(AnnUsearchValue &&other) noexcept
	{
		/* Only unpublished payloads move into fresh USearch entries. */
		assert(last_visible.load(std::memory_order_relaxed) ==
		       UINT64_MAX);
		assert(other.last_visible.load(std::memory_order_relaxed) ==
		       UINT64_MAX);
		std::swap(vector, other.vector);
		std::swap(data, other.data);
		return *this;
	}

	~AnnUsearchValue() noexcept
	{
		ann_vector_unref(vector);
	}
};

using AnnGraphAllocator = AnnUsearchAllocator<std::byte>;
using AnnGraph = usearch::transactional_ram_index<AnnUsearchValue, uint64_t,
	uint32_t, double, AnnGraphAllocator>;

/** Current visibility of a slot; the immutable graph owns its coordinates. */
struct ann_usearch_entry {
	/** Next free slot after GC releases the label. */
	uint32_t next_free;
	/** Current-view membership. */
	bool live;
	/** True after GC releases the label while retaining navigation. */
	bool reclaimed;
};

/** Open-addressed label lookup with backward-shift deletion. */
struct ann_usearch_lookup_entry {
	/** Storage-layer label. */
	uint64_t label;
	/** Physical graph slot corresponding to the label. */
	uint32_t slot;
	/** Whether the bucket holds a label. */
	bool occupied;
};

/** One working generation or a pinned snapshot of its graph. */
struct ann_backend {
	/** Scalar and dimensional configuration. */
	struct ann_config config;
	/** Allocation callbacks for this header and its owned storage. */
	struct ann_memory memory;
	/** Graph connectivity and default construction and search widths. */
	struct ann_hnsw_config options;
	/** Owned bytes including pages pinned by snapshots and undo records. */
	uint64_t retained_bytes = sizeof(*this);
	/** Mutable graph, released at generation retirement. */
	std::optional<AnnGraph> graph;
	/** Immutable root borrowed by readers without taking references. */
	std::optional<AnnGraph::snapshot_t> view;
	/** Source header retained to keep allocator counters alive. */
	struct ann_backend *source = nullptr;
	/** Index and snapshot references managed by the writer. */
	size_t refs = 1;
	/** Last issued snapshot ID on the writer, or this view's own ID. */
	uint64_t snapshot_id = 0;
	/** Slot-indexed live flags. */
	struct ann_usearch_entry *entries = nullptr;
	/** Label-to-slot lookup. */
	struct ann_usearch_lookup_entry *lookup = nullptr;
	/** First GC-safe slot available for replacement. */
	uint32_t free_head = AnnGraph::missing_k;
	/** Number of reusable slots. */
	uint32_t reclaim_count = 0;
	/** Power-of-two lookup table size. */
	size_t lookup_capacity = 0;
	/** Number of slots covered by preallocated Tarantool metadata. */
	uint32_t capacity = 0;
	/** Number of live records. */
	uint32_t live_count = 0;
	/** Top of the change stack. */
	struct ann_change *pending = nullptr;

	ann_backend(const struct ann_config &cfg, struct ann_memory mem,
		    struct ann_hnsw_config opts) noexcept
		: config{cfg.dimension, cfg.metric, nullptr}, memory(mem),
		  options(opts) {}
};

/** Prepared version change carrying an allocation-free graph savepoint. */
struct ann_change {
	/** Owning generation. */
	struct ann_backend *backend;
	/** Older applied change. */
	struct ann_change *previous;
	/** Storage-layer version label. */
	uint64_t label;
	/** Coordinates retained until finish; NULL for retirement. */
	struct ann_vector *vector;
	/** Physical graph slot affected by this change. */
	uint32_t slot;
	/** Whether apply published the change. */
	bool applied;
	/** Whether rollback consumed the change. */
	bool rolled_back;
	/** A nested insertion must survive a rollback to this savepoint. */
	bool has_committed_insert;
	/** Whether preparation reserved a reclaimed slot. */
	bool reused;
	/** Graph before an applied insertion or replacement. */
	std::optional<AnnGraph::snapshot_t> savepoint;
};

/** Bind a private allocation to the generation accounting. */
static void *
ann_usearch_alloc(struct ann_backend *backend, size_t size)
{
	void *ptr = backend->memory.alloc(backend->memory.ctx, size);
	if (ptr != nullptr)
		backend->retained_bytes += size;
	return ptr;
}

static void
ann_usearch_free(struct ann_backend *backend, void *ptr, size_t size)
{
	if (ptr == nullptr)
		return;
	backend->retained_bytes -= size;
	backend->memory.free(backend->memory.ctx, ptr, size);
}

/** Find a label before reaching the first empty bucket. */
static size_t
ann_usearch_lookup_find(const struct ann_usearch_lookup_entry *lookup,
			size_t capacity, uint64_t label)
{
	if (capacity == 0)
		return SIZE_MAX;
	size_t at = mix_bits(label) & (capacity - 1);
	while (lookup[at].occupied) {
		if (lookup[at].label == label)
			return at;
		at = (at + 1) & (capacity - 1);
	}
	return SIZE_MAX;
}

/** Insert into a table whose occupied load is at most one half. */
static void
ann_usearch_lookup_insert(struct ann_usearch_lookup_entry *lookup,
			  size_t capacity, uint64_t label, uint32_t slot)
{
	assert(capacity != 0);
	size_t at = mix_bits(label) & (capacity - 1);
	while (lookup[at].occupied)
		at = (at + 1) & (capacity - 1);
	lookup[at].label = label;
	lookup[at].slot = slot;
	lookup[at].occupied = true;
}

/** Finds a retained label; graph slots remain stable until rebuilding. */
static int64_t
ann_usearch_find(const struct ann_backend *backend, uint64_t label)
{
	size_t at = ann_usearch_lookup_find(backend->lookup,
					    backend->lookup_capacity, label);
	if (at == SIZE_MAX)
		return -1;
	return backend->lookup[at].slot;
}

/** Close the deleted probe gap without retaining historical tombstones. */
static void
ann_usearch_lookup_erase(struct ann_backend *backend, uint64_t label)
{
	struct ann_usearch_lookup_entry *lookup = backend->lookup;
	size_t capacity = backend->lookup_capacity;
	size_t mask = capacity - 1;
	size_t hole = ann_usearch_lookup_find(lookup, capacity, label);
	assert(hole != SIZE_MAX);
	for (size_t at = (hole + 1) & mask; lookup[at].occupied;
	     at = (at + 1) & mask) {
		size_t home = mix_bits(lookup[at].label) & mask;
		if (((at - home) & mask) >= ((at - hole) & mask)) {
			lookup[hole] = lookup[at];
			hole = at;
		}
	}
	lookup[hole].occupied = false;
}

/** Query coordinates and byte order independent of their lifetime owner. */
struct ann_coordinate_ref {
	/** Native floats or packed little-endian bytes. */
	const void *data;
	/** Whether coordinates need a packed little-endian load. */
	bool packed;
};

/** Shared cancellation reason for the metric and USearch callback. */
struct ann_usearch_control {
	/** Tarantool deadline, work counter and stop callback. */
	struct ann_search_control *control;
	/** First terminal condition observed by this operation. */
	enum ann_status status = ANN_OK;

	/** Preserve the first cancellation or work-limit status. */
	bool
	check(bool step) noexcept
	{
		if (control != nullptr && status == ANN_OK) {
			status = step ? ann_search_control_step(control) :
				ann_search_control_poll(control);
		}
		return status == ANN_OK;
	}

	/** Convert the operation status into a native cancellation decision. */
	static usearch::continuation_t
	poll(void *ctx) noexcept
	{
		auto *state = static_cast<struct ann_usearch_control *>(ctx);
		if (state->check(true))
			return usearch::continuation_t::continue_k;
		return usearch::continuation_t::cancel_k;
	}
};

/** Request-local metric with bounded staging independent of graph size. */
struct ann_usearch_metric {
	using is_transparent = void;

	/** Common distance and numeric representation. */
	const struct ann_config &config;
	/** Cumulative work and cancellation for the whole operation. */
	struct ann_usearch_control &state;
	/** Query of the current scoring round. */
	struct ann_coordinate_ref query = {};
	/** Exact distances waiting for USearch to drain the round. */
	std::array<double, 64> distances{};
	/** Number of staged distances. */
	size_t count = 0;
	/** Offset of the next distance delivered to the result predicate. */
	size_t next_distance = 0;

	void
	reset(struct ann_coordinate_ref value) noexcept
	{
		query = value;
		count = 0;
	}

	/** Reuse the stored coordinate representation in construction. */
	void
	reset(const AnnUsearchValue &value) noexcept
	{
		bool packed = !ANN_COORDINATES_NATIVE_LE &&
			      ann_vector_is_borrowed(value.vector);
		struct ann_coordinate_ref coords = {
			value.data, packed,
		};
		reset(coords);
	}

	/** Score one member of the native batch using the shared budget. */
	usearch::metric_staging_t
	push(const AnnUsearchValue &value) noexcept
	{
		if (count == distances.size() || state.status != ANN_OK)
			return usearch::metric_staging_t::refused_k;
		bool packed = !ANN_COORDINATES_NATIVE_LE &&
			      ann_vector_is_borrowed(value.vector);
		if (config.metric == ANN_COSINE) {
			/* Both search and construction validate first. */
			state.status = ann_distance_cosine_validated(
				query.data, query.packed, value.data, packed,
				config.dimension, state.control,
				&distances[count]);
		} else {
			state.status = ann_distance_raw(
				query.data, query.packed, value.data, packed,
				config.dimension, config.metric, state.control,
				&distances[count]);
		}
		if (state.status != ANN_OK)
			return usearch::metric_staging_t::refused_k;
		++count;
		return usearch::metric_staging_t::staged_k;
	}

	/** Expose the batch while keeping distances available to admission. */
	void
	drain(unum::usearch::compat::span<double> out, double) noexcept
	{
		assert(out.size() == count);
		memcpy(out.data(), distances.data(), count * sizeof(double));
		next_distance = 0;
		count = 0;
	}

	/** Snapshot search admits every row of the drained batch in order. */
	double
	take_distance() noexcept
	{
		assert(next_distance < distances.size());
		return distances[next_distance++];
	}
};

/** Prefer a Tarantool terminal status to native cancellation. */
static enum ann_status
ann_usearch_status(status_t status, const struct ann_usearch_control &state)
{
	if (state.status != ANN_OK)
		return state.status;
	switch (status) {
	case status_t::success_k:
		return ANN_OK;
	case status_t::bad_alloc_k:
		return ANN_OUT_OF_MEMORY;
	case status_t::cancelled_k:
		return ANN_STOPPED;
	default:
		return ANN_INVALID;
	}
}

static enum ann_status
ann_usearch_create(const struct ann_config *config,
		   const struct ann_memory *memory,
		   struct ann_backend **out)
{
	if (out == nullptr)
		return ANN_INVALID;
	*out = nullptr;
	if (config == nullptr || memory == nullptr ||
	    memory->alloc == nullptr || memory->free == nullptr ||
	    config->dimension == 0 ||
	    ((size_t)config->dimension * sizeof(float)) / sizeof(float) !=
		config->dimension ||
	    (unsigned)config->metric > ANN_IP)
		return ANN_INVALID;
	struct ann_hnsw_config options = {16, 200, 64};
	if (config->algorithm != nullptr)
		options = *static_cast<const struct ann_hnsw_config *>(
			config->algorithm);
	if (options.connectivity < 2 || options.connectivity > UINT32_MAX / 2 ||
	    options.expansion_add == 0 || options.expansion_search == 0)
		return ANN_INVALID;
	void *storage = memory->alloc(memory->ctx, sizeof(struct ann_backend));
	if (storage == nullptr)
		return ANN_OUT_OF_MEMORY;
	auto *backend = new(storage) ann_backend(*config, *memory, options);
	backend->graph.emplace(
		AnnGraphAllocator{*memory, &backend->retained_bytes},
		AnnGraph::config_t{options.connectivity, AnnGraph::missing_k});
	*out = backend;
	return ANN_OK;
}

/** Keep the allocator's counters alive until the last graph root is gone. */
static void
ann_usearch_unref(struct ann_backend *backend)
{
	if (--backend->refs != 0)
		return;
	struct ann_memory memory = backend->memory;
	std::destroy_at(backend);
	memory.free(memory.ctx, backend, sizeof(*backend));
}

/** Release the completed change and its savepoint. */
static void
ann_usearch_finish(struct ann_change *change);

static void
ann_usearch_destroy(struct ann_backend *backend)
{
	if (backend == nullptr)
		return;
	if (backend->view) {
		auto *source = backend->source;
		ann_usearch_unref(backend);
		ann_usearch_unref(source);
		return;
	}
	while (backend->pending != nullptr)
		ann_usearch_finish(backend->pending);
	ann_usearch_free(backend, backend->entries,
			 (size_t)backend->capacity * sizeof(*backend->entries));
	ann_usearch_free(backend, backend->lookup,
			 backend->lookup_capacity * sizeof(*backend->lookup));
	backend->graph.reset();
	ann_usearch_unref(backend);
}

/** Freeze graph topology and coordinates with a single root reference. */
static enum ann_status
ann_usearch_snapshot(struct ann_backend *backend,
		     const struct ann_memory *memory,
		     struct ann_backend **out)
{
	if (out == nullptr)
		return ANN_INVALID;
	*out = nullptr;
	if (backend == nullptr || !backend->graph || memory == nullptr ||
	    memory->alloc == nullptr || memory->free == nullptr)
		return ANN_INVALID;
	if (backend->snapshot_id == UINT64_MAX)
		return ANN_OUT_OF_MEMORY;
	void *storage = memory->alloc(memory->ctx, sizeof(struct ann_backend));
	if (storage == nullptr)
		return ANN_OUT_OF_MEMORY;
	auto *view = new(storage)
		ann_backend(backend->config, *memory, backend->options);
	view->view.emplace(backend->graph->snapshot());
	view->snapshot_id = ++backend->snapshot_id;
	++backend->refs;
	view->source = backend;
	*out = view;
	return ANN_OK;
}

/**
 * The graph grows as rows are published. Reserve only Tarantool's slot
 * metadata. This does not raise the physical graph limit.
 */
static enum ann_status
ann_usearch_reserve(struct ann_backend *backend, uint32_t capacity)
{
	if (backend == nullptr || !backend->graph)
		return ANN_INVALID;
	if (backend->pending != nullptr && !backend->pending->applied)
		return ANN_BUSY;
	if (capacity <= backend->capacity)
		return ANN_OK;
	if ((size_t)capacity > SIZE_MAX / sizeof(*backend->entries))
		return ANN_INVALID;
	size_t lookup_capacity = 8;
	while (lookup_capacity / 2 < capacity) {
		if (lookup_capacity > SIZE_MAX / sizeof(*backend->lookup) / 2)
			return ANN_INVALID;
		lookup_capacity *= 2;
	}
	size_t size = (size_t)capacity * sizeof(*backend->entries);
	size_t lookup_size = lookup_capacity * sizeof(*backend->lookup);
	struct ann_usearch_entry *entries =
		(struct ann_usearch_entry *)ann_usearch_alloc(backend, size);
	if (entries == nullptr)
		return ANN_OUT_OF_MEMORY;
	struct ann_usearch_lookup_entry *lookup =
		(struct ann_usearch_lookup_entry *)ann_usearch_alloc(
			backend, lookup_size);
	if (lookup == nullptr) {
		ann_usearch_free(backend, entries, size);
		return ANN_OUT_OF_MEMORY;
	}
	memset(lookup, 0, lookup_size);
	if (backend->graph->size() != 0) {
		memcpy(entries, backend->entries, backend->graph->size() *
		       sizeof(*entries));
		for (size_t i = 0; i < backend->lookup_capacity; ++i) {
			const auto &bucket = backend->lookup[i];
			if (!bucket.occupied)
				continue;
			ann_usearch_lookup_insert(lookup, lookup_capacity,
						  bucket.label, bucket.slot);
		}
	}
	ann_usearch_free(backend, backend->entries,
			 (size_t)backend->capacity * sizeof(*entries));
	ann_usearch_free(backend, backend->lookup,
			 backend->lookup_capacity * sizeof(*lookup));
	backend->entries = entries;
	backend->lookup = lookup;
	backend->lookup_capacity = lookup_capacity;
	backend->capacity = capacity;
	return ANN_OK;
}

/** Reserve publication metadata and retain the input vector. */
static enum ann_status
ann_usearch_prepare_shared(struct ann_backend *backend, uint64_t label,
			   struct ann_vector *vector,
			   struct ann_change **out)
{
	if (out == nullptr)
		return ANN_INVALID;
	*out = nullptr;
	if (backend == nullptr || !backend->graph || vector == nullptr)
		return ANN_INVALID;
	if (backend->pending != nullptr && !backend->pending->applied)
		return ANN_BUSY;
	uint32_t dimension = ann_vector_dimension(vector);
	const void *data = ann_vector_data(vector);
	if (dimension != backend->config.dimension)
		return ANN_INVALID;
	if (ann_usearch_find(backend, label) >= 0)
		return ANN_EXISTS;
	enum ann_status valid = ann_vector_is_borrowed(vector) ?
		ann_vector_validate_le(data, dimension,
				       backend->config.metric) :
		ann_vector_validate_f32(
			(const float *)data, dimension,
			backend->config.metric);
	if (valid != ANN_OK)
		return ANN_INVALID;
	if (backend->free_head == AnnGraph::missing_k &&
	    backend->graph->size() == backend->capacity) {
		if (backend->capacity == AnnGraph::missing_k)
			return ANN_OUT_OF_MEMORY;
		uint32_t next = backend->capacity == 0 ? 4 :
			backend->capacity > UINT32_MAX / 2 ?
			UINT32_MAX : backend->capacity * 2;
		enum ann_status status =
			ann_usearch_reserve(backend, next);
		if (status != ANN_OK)
			return status;
	}
	void *storage = ann_usearch_alloc(backend, sizeof(struct ann_change));
	if (storage == nullptr)
		return ANN_OUT_OF_MEMORY;
	struct ann_change *change = new(storage) ann_change{};
	change->backend = backend;
	change->previous = backend->pending;
	change->label = label;
	change->slot = backend->graph->size();
	ann_vector_ref(vector);
	change->vector = vector;
	if (backend->free_head != AnnGraph::missing_k) {
		change->reused = true;
		change->slot = backend->free_head;
		const auto &entry = backend->entries[change->slot];
		assert(entry.reclaimed && !entry.live);
		assert(backend->reclaim_count > 0);
		backend->free_head = entry.next_free;
		--backend->reclaim_count;
	}
	backend->pending = change;
	*out = change;
	return ANN_OK;
}

static bool
ann_usearch_contains(const struct ann_backend *backend, uint64_t label)
{
	return backend != nullptr && backend->graph &&
	       ann_usearch_find(backend, label) >= 0;
}

static uint64_t
ann_usearch_reclaimable(const struct ann_backend *backend, uint64_t *size)
{
	*size = backend->view ? backend->view->size() : backend->graph->size();
	return backend->reclaim_count;
}

/** Keep the live count in sync with independent visibility changes. */
static void
ann_usearch_set_entry_live(struct ann_backend *backend,
			   struct ann_usearch_entry *entry, bool live)
{
	backend->live_count -= entry->live;
	entry->live = live;
	backend->live_count += live;
}

/** Publish the native write before updating label visibility. */
static enum ann_status
ann_usearch_apply(struct ann_change *change,
		  struct ann_search_control *control)
{
	if (change == nullptr || change->backend->pending != change ||
	    change->applied || change->rolled_back)
		return ANN_INVALID;
	struct ann_usearch_control state = {control};
	if (!state.check(false))
		return state.status;
	struct ann_backend *backend = change->backend;
	struct ann_usearch_entry *entry = &backend->entries[change->slot];

	auto savepoint = backend->graph->snapshot();
	AnnUsearchValue value(change->vector);
	struct ann_usearch_metric metric = {backend->config, state};
	AnnGraph::traversal_context_t scratch(
		0, AnnGraphAllocator{backend->memory, nullptr});
	/*
	 * Construction cannot find more neighbors than existing slots. Native
	 * USearch still reserves scratch using the requested width on an empty
	 * graph, so bound it before drawing from a rebuild's quota reserve.
	 */
	uint32_t expansion = std::min(backend->options.expansion_add,
				      backend->graph->size());
	AnnGraph::operation_t options{
		expansion,
		{ann_usearch_control::poll, &state},
	};
	const status_t result = change->reused ?
		backend->graph->replace(change->slot, change->label,
					std::move(value), metric, scratch,
					options) :
		backend->graph->insert(change->label, std::move(value),
				       metric, scratch, options).status;
	if (result != status_t::success_k)
		return ann_usearch_status(result, state);
	if (!state.check(false)) {
		[[maybe_unused]] auto restored =
			backend->graph->restore(savepoint);
		assert(restored == status_t::success_k);
		return state.status;
	}

	/*
	 * The graph write has finished. Publish visibility and label lookup
	 * together without allocating or yielding.
	 */
	change->savepoint.emplace(std::move(savepoint));
	*entry = {AnnGraph::missing_k, true, false};
	ann_usearch_lookup_insert(backend->lookup, backend->lookup_capacity,
				  change->label, change->slot);
	++backend->live_count;
	change->applied = true;
	return ANN_OK;
}

/** Link a vacant routing slot without allocating during GC or rollback. */
static void
ann_usearch_release_slot(struct ann_backend *backend, uint32_t slot)
{
	auto &entry = backend->entries[slot];
	assert(!entry.live && backend->reclaim_count < backend->capacity);
	entry.reclaimed = true;
	entry.next_free = backend->free_head;
	backend->free_head = slot;
	++backend->reclaim_count;
}

/**
 * GC changes admission without copying a pinned graph page. Older readers
 * may observe either value of the cutoff: both admit their snapshot ID.
 * New readers acquire the cutoff when the writer hands them their view.
 */
static void
ann_usearch_reclaim_slot(struct ann_backend *backend, uint32_t slot)
{
	auto root = backend->graph->snapshot();
	const auto &value = root.published_value_of(slot);
	value.last_visible.store(backend->snapshot_id,
				 std::memory_order_relaxed);
	ann_usearch_release_slot(backend, slot);
}

/** Restore the saved graph and metadata without allocations. */
static void
ann_usearch_rollback(struct ann_change *change)
{
	if (change == nullptr || change->rolled_back)
		return;
	struct ann_backend *backend = change->backend;
	assert(backend->pending == change);
	change->rolled_back = true;
	if (!change->applied) {
		if (change->reused)
			ann_usearch_release_slot(backend, change->slot);
		return;
	}
	change->applied = false;
	struct ann_usearch_entry *entry = &backend->entries[change->slot];
	ann_usearch_lookup_erase(backend, change->label);
	ann_usearch_set_entry_live(backend, entry, false);
	if (change->has_committed_insert) {
		/* The newer root still needs this slot for routing. */
		ann_usearch_reclaim_slot(backend, change->slot);
		return;
	}
	[[maybe_unused]] auto restored =
		backend->graph->restore(*change->savepoint);
	assert(restored == status_t::success_k);
	if (change->reused)
		ann_usearch_release_slot(backend, change->slot);
}

static void
ann_usearch_finish(struct ann_change *change)
{
	if (change == nullptr)
		return;
	struct ann_backend *backend = change->backend;
	assert(backend->pending == change);
	backend->pending = change->previous;
	if (change->reused && !change->applied && !change->rolled_back)
		ann_usearch_release_slot(backend, change->slot);
	if (backend->pending != nullptr &&
	    (change->has_committed_insert || change->applied))
		backend->pending->has_committed_insert = true;
	ann_vector_unref(change->vector);
	std::destroy_at(change);
	ann_usearch_free(backend, change, sizeof(*change));
}

/** Change visibility without removing the routing node. */
static enum ann_status
ann_usearch_set_live(struct ann_backend *backend, uint64_t label, bool live)
{
	if (backend == nullptr || !backend->graph)
		return ANN_INVALID;
	int64_t slot = ann_usearch_find(backend, label);
	if (slot < 0)
		return ANN_NOT_FOUND;
	ann_usearch_set_entry_live(backend, &backend->entries[slot], live);
	return ANN_OK;
}

/** Check membership in the working graph results. */
static bool
ann_usearch_is_live(const struct ann_backend *backend, uint64_t label)
{
	if (backend == nullptr || !backend->graph)
		return false;
	int64_t slot = ann_usearch_find(backend, label);
	return slot >= 0 && backend->entries[slot].live;
}

/** Release a label and its slot for replacement. */
static enum ann_status
ann_usearch_reclaim(struct ann_backend *backend, uint64_t label)
{
	if (backend == nullptr || !backend->graph)
		return ANN_INVALID;
	if (backend->pending != nullptr)
		return ANN_BUSY;
	int64_t slot = ann_usearch_find(backend, label);
	if (slot < 0 || backend->entries[slot].live)
		return ANN_NOT_FOUND;
	/* Navigation remains valid until a successful slot replacement. */
	ann_usearch_lookup_erase(backend, label);
	ann_usearch_reclaim_slot(backend, slot);
	return ANN_OK;
}

/** Retain the best distinct candidates among all rows scored by the walk. */
static void
ann_usearch_offer(struct ann_candidate *out, uint32_t &count, uint32_t limit,
		  const struct ann_candidate &candidate,
		  const struct ann_hnsw_search_opts &order)
{
	if (count == limit && candidate.distance > out[count - 1].distance)
		return;
	auto before = [&order](const struct ann_candidate &a,
			       const struct ann_candidate &b) {
		if (a.distance != b.distance)
			return a.distance < b.distance;
		return order.compare_equal(&a, &b, order.compare_ctx) < 0;
	};
	auto *pos = std::lower_bound(out, out + count, candidate, before);
	if (pos == out + limit ||
	    (pos != out + count && !before(candidate, *pos)))
		return;
	if (count < limit)
		++count;
	std::move_backward(pos, out + count - 1, out + count);
	*pos = candidate;
}

/** Return the candidate identified by a match in the pinned root. */
static inline struct ann_candidate
ann_usearch_candidate(const AnnGraph::snapshot_t &graph,
		      const AnnGraph::scored_node_t &match)
{
	const auto row = graph.at(match.node_id);
	assert(row.status == status_t::success_k);
	return {*row.value.key, match.distance, row.value.value->vector};
}

/** Keep only one physical node per result in USearch's stopping width. */
static bool
ann_usearch_admit(const AnnGraph::snapshot_t &graph,
		  const AnnGraph::traversal_context_t &scratch,
		  uint32_t width, const struct ann_candidate &candidate,
		  const struct ann_hnsw_search_opts &order,
		  struct ann_usearch_control &state)
{
	const auto &admitted = scratch.admitted;
	/* A full native buffer won't retain a row tied with its worst one. */
	if (admitted.empty() || (admitted.size() == width &&
				 candidate.distance >= admitted.top().distance))
		return true;
	auto closer = [](const auto &item, double distance) {
		return item.distance < distance;
	};
	auto *match = std::lower_bound(admitted.begin(), admitted.end(),
				       candidate.distance, closer);
	for (; match != admitted.end() && match->distance == candidate.distance;
	     ++match) {
		if (!state.check(true))
			return false;
		const auto existing = ann_usearch_candidate(graph, *match);
		if (order.compare_equal(&existing, &candidate,
					order.compare_ctx) == 0)
			return false;
	}
	return true;
}

/** Walk a pinned root with request-local scratch and metric. */
static enum ann_status
ann_usearch_search(struct ann_backend *backend, const float *query,
		   const struct ann_search_opts *opts,
		   struct ann_candidate *out, uint32_t *out_count)
{
	if (out_count != nullptr)
		*out_count = 0;
	if (opts != nullptr && opts->stats != nullptr)
		*opts->stats = {};
	if (backend == nullptr || query == nullptr || opts == nullptr ||
	    opts->control == nullptr || out_count == nullptr ||
	    (opts->candidate_limit != 0 && out == nullptr) ||
	    opts->query_dimension != backend->config.dimension ||
	    (opts->filter != nullptr && opts->filter->accept == nullptr) ||
	    (backend->view && opts->filter == nullptr))
		return ANN_INVALID;
	const auto *algorithm =
		static_cast<const struct ann_hnsw_search_opts *>(
			opts->algorithm);
	uint32_t expansion = algorithm != nullptr ? algorithm->expansion :
			     backend->options.expansion_search;
	const struct ann_memory &memory = opts->memory != nullptr ?
					  *opts->memory : backend->memory;
	if (expansion == 0 || memory.alloc == nullptr || memory.free == nullptr)
		return ANN_INVALID;
	enum ann_status status = ann_query_validate(
		query, backend->config.dimension, backend->config.metric,
		opts->control);
	if (status != ANN_OK || opts->candidate_limit == 0)
		return status;

	/*
	 * Only a writer takes a new root reference. Frozen readers use their
	 * pinned root directly, with an independent metric and scratch buffers.
	 */
	std::optional<AnnGraph::snapshot_t> current;
	if (!backend->view)
		current.emplace(backend->graph->snapshot());
	const auto &graph = backend->view ? *backend->view : *current;
	const uint32_t limit = std::min(opts->candidate_limit, graph.size());
	if (limit == 0)
		return ANN_OK;
	const uint32_t width = std::clamp(expansion, limit, graph.size());
	struct ann_usearch_control state = {opts->control};
	AnnGraph::traversal_context_t scratch(
		0, AnnGraphAllocator{memory, nullptr});
	struct ann_usearch_metric metric = {backend->config, state};
	AnnGraph::operation_t options{
		width,
		{ann_usearch_control::poll, &state},
		/* Avoid linear shifts in wide routing lists. */
		width >= 4096,
	};
	bool ordered = algorithm != nullptr &&
		       algorithm->compare_equal != nullptr;
	bool exhaustive = width == graph.size();
	uint32_t count = 0;
	auto predicate = [&](uint32_t slot, uint64_t label,
			     const AnnUsearchValue &value) noexcept {
		const double distance = ordered ? metric.take_distance() : 0;
		bool reclaimed = backend->view ?
			value.last_visible.load(std::memory_order_relaxed) <
				backend->snapshot_id :
			backend->entries[slot].reclaimed;
		if (reclaimed || !state.check(true))
			return false;
		bool accepted = opts->filter == nullptr ?
			backend->entries[slot].live :
			opts->filter->accept(label, value.vector,
					     opts->filter->ctx);
		if (!accepted || !ordered)
			return accepted;
		struct ann_candidate candidate = {
			label, distance, value.vector,
		};
		/*
		 * An exhaustive walk visits every slot. Only narrower walks
		 * need a distinct native result set to decide when to stop.
		 */
		if (!exhaustive && !ann_usearch_admit(graph, scratch, width,
						      candidate, *algorithm,
						      state))
			return false;
		ann_usearch_offer(out, count, limit, candidate, *algorithm);
		return !exhaustive;
	};
	const status_t result = graph.search(
		ann_coordinate_ref{query, false}, limit, metric, scratch,
		options, predicate);
	if (opts->stats != nullptr) {
		*opts->stats = {
			scratch.telemetry.computed_distances,
			scratch.telemetry.visited_members,
			scratch.telemetry.restarts,
		};
	}
	if (result != status_t::success_k)
		return ann_usearch_status(result, state);
	if (!ordered) {
		for (const auto &match : scratch.results) {
			if (!state.check(true))
				return state.status;
			out[count++] = ann_usearch_candidate(graph, match);
		}
	}
	if (!state.check(false))
		return state.status;
	*out_count = count;
	return ANN_OK;
}

/** Report retained bytes and physical slot accounting. */
static void
ann_usearch_stat(const struct ann_backend *backend,
		 struct ann_backend_stats *out)
{
	memset(out, 0, sizeof(*out));
	out->resident_bytes = backend->retained_bytes;
	out->graph_layers = 1;
	if (backend->graph) {
		out->capacity = backend->capacity;
		out->live = backend->live_count;
		out->retired = backend->graph->size() - backend->live_count;
		out->reclaimable = backend->reclaim_count;
		out->lookup_bytes = (uint64_t)backend->capacity *
			sizeof(*backend->entries) +
			(uint64_t)backend->lookup_capacity *
			 sizeof(*backend->lookup);
	}
	out->graph_bytes = out->resident_bytes - out->lookup_bytes;
}

extern "C" const struct ann_backend_ops ann_usearch_ops = {
	"usearch", ann_usearch_create, ann_usearch_destroy,
	ann_usearch_reserve, ann_usearch_prepare_shared,
	ann_usearch_contains, ann_usearch_reclaimable, ann_usearch_apply,
	ann_usearch_rollback, ann_usearch_finish, ann_usearch_set_live,
	ann_usearch_is_live, ann_usearch_reclaim, ann_usearch_search,
	ann_usearch_stat, ann_usearch_snapshot,
};
