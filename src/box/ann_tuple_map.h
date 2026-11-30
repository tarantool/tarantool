/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "lib/ann/ann_backend.h"

#if defined(__cplusplus)
extern "C" {
#endif

/** Recyclable label and tuple-address binding for one memtx VECTOR index. */
struct ann_tuple_map {
	/** Maintain reverse lookup by address for tuple bindings. */
	bool index_addresses;
	/** Allocation owner shared with the ANN backend. */
	struct ann_memory memory;
	/** Borrowed tuple addresses indexed by label minus one. */
	const void **tuples;
	/** Caller values for live slots; free-list links for vacant slots. */
	uintptr_t *values;
	/** Head of the vacant-slot list, or zero. */
	uint32_t free_head;
	/** Number of currently occupied bindings. */
	uint32_t live_count;
	/** Open-addressed table of labels indexed by tuple address. */
	uint32_t *hash;
	/** High-water mark of assigned slots. */
	uint32_t count;
	/** Allocated tuple-address slots. */
	uint32_t capacity;
	/** Power-of-two hash table size. */
	size_t hash_capacity;
};

/** Initialize a map without allocating. */
void
ann_tuple_map_create(struct ann_tuple_map *map,
		     const struct ann_memory *memory, bool index_addresses);

/** Release map storage. The caller owns the tuples. */
void
ann_tuple_map_destroy(struct ann_tuple_map *map);

/** Find a tuple address, returning zero when absent. */
uint64_t
ann_tuple_map_find(const struct ann_tuple_map *map, const void *tuple);

/** Reserve space for one new binding before graph mutation. */
enum ann_status
ann_tuple_map_prepare(struct ann_tuple_map *map);

/**
 * After a successful prepare, bind a new, non-NULL tuple without allocating.
 * Return its label with the corresponding caller value set to zero.
 */
uint64_t
ann_tuple_map_insert(struct ann_tuple_map *map, const void *tuple);

/** Return the tuple for a live label, or NULL if it is unbound. */
const void *
ann_tuple_map_get(const struct ann_tuple_map *map, uint64_t label);

/** Recycle a live label from a map without reverse lookup. */
void
ann_tuple_map_release_label(struct ann_tuple_map *map, uint32_t label);

/** Recycle the tuple's label and return it, or return zero if absent. */
uint64_t
ann_tuple_map_remove(struct ann_tuple_map *map, const void *tuple);

#if defined(__cplusplus)
} /* extern "C" */
#endif
