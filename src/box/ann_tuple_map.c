/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "ann_tuple_map.h"

#include <assert.h>
#include <stdint.h>
#include <string.h>

/** Mix the pointer bits, including bits above the alignment. */
static size_t
ann_tuple_hash(const void *tuple)
{
	uint64_t value = (uintptr_t)tuple;
	value ^= value >> 30;
	value *= UINT64_C(0xbf58476d1ce4e5b9);
	value ^= value >> 27;
	value *= UINT64_C(0x94d049bb133111eb);
	return value ^ (value >> 31);
}

/** Publish a tuple-to-label mapping in a preallocated table. */
static void
ann_tuple_hash_insert(uint32_t *hash, size_t capacity,
		      const void *tuple, uint32_t label)
{
	size_t at = ann_tuple_hash(tuple) & (capacity - 1);
	while (hash[at] != 0)
		at = (at + 1) & (capacity - 1);
	hash[at] = label;
}

void
ann_tuple_map_create(struct ann_tuple_map *map,
		     const struct ann_memory *memory, bool index_addresses)
{
	memset(map, 0, sizeof(*map));
	map->memory = *memory;
	map->index_addresses = index_addresses;
}

/** Size of the single allocation holding tuples, caller values and buckets. */
static uint64_t
ann_tuple_map_size(uint32_t capacity, uint64_t hash_capacity)
{
	return (uint64_t)capacity * (sizeof(void *) + sizeof(uintptr_t)) +
	       hash_capacity * sizeof(uint32_t);
}

/** Return the combined allocation to its owner. */
static void
ann_tuple_map_free_storage(struct ann_tuple_map *map)
{
	if (map->tuples == NULL)
		return;
	size_t size = ann_tuple_map_size(map->capacity, map->hash_capacity);
	map->memory.free(map->memory.ctx, map->tuples, size);
}

void
ann_tuple_map_destroy(struct ann_tuple_map *map)
{
	ann_tuple_map_free_storage(map);
	memset(map, 0, sizeof(*map));
}

/** Return the bucket containing the tuple, or SIZE_MAX if it is absent. */
static size_t
ann_tuple_map_lookup(const struct ann_tuple_map *map, const void *tuple)
{
	if (map->hash_capacity == 0)
		return SIZE_MAX;
	size_t mask = map->hash_capacity - 1;
	size_t at = ann_tuple_hash(tuple) & mask;
	while (map->hash[at] != 0) {
		if (map->tuples[map->hash[at] - 1] == tuple)
			return at;
		at = (at + 1) & mask;
	}
	return SIZE_MAX;
}

uint64_t
ann_tuple_map_find(const struct ann_tuple_map *map, const void *tuple)
{
	assert(map->index_addresses);
	size_t at = ann_tuple_map_lookup(map, tuple);
	return at == SIZE_MAX ? 0 : map->hash[at];
}

enum ann_status
ann_tuple_map_prepare(struct ann_tuple_map *map)
{
	if (map->free_head != 0 || map->count < map->capacity)
		return ANN_OK;
	if (map->count == UINT32_MAX)
		return ANN_INVALID;
	uint64_t slots = map->capacity == 0 ? 8 : (uint64_t)map->capacity * 2;
	/* The last doubling reserves all nonzero 32-bit labels. */
	uint32_t capacity = slots > UINT32_MAX ? UINT32_MAX : (uint32_t)slots;
	uint64_t buckets = map->index_addresses ? slots * 2 : 0;
	uint64_t size = ann_tuple_map_size(capacity, buckets);
#if SIZE_MAX < UINT64_MAX
	if (size > SIZE_MAX)
		return ANN_INVALID;
#endif
	const void **tuples = map->memory.alloc(map->memory.ctx, size);
	if (tuples == NULL)
		return ANN_OUT_OF_MEMORY;
	uintptr_t *values = (uintptr_t *)(tuples + capacity);
	uint32_t *hash = (uint32_t *)(values + capacity);
	memset(hash, 0, buckets * sizeof(*hash));
	if (map->count != 0) {
		memcpy(tuples, map->tuples, map->count * sizeof(*tuples));
		memcpy(values, map->values, map->count * sizeof(*values));
	}
	/* Growth is only needed when every slot is live. */
	if (map->index_addresses) {
		for (uint32_t i = 0; i < map->count; ++i)
			ann_tuple_hash_insert(hash, buckets, tuples[i], i + 1);
	}
	ann_tuple_map_free_storage(map);
	map->tuples = tuples;
	map->values = values;
	map->hash = hash;
	map->capacity = capacity;
	map->hash_capacity = buckets;
	return ANN_OK;
}

uint64_t
ann_tuple_map_insert(struct ann_tuple_map *map, const void *tuple)
{
	assert(tuple != NULL &&
	       (map->free_head != 0 || map->count < map->capacity) &&
	       (!map->index_addresses || ann_tuple_map_find(map, tuple) == 0));
	uint32_t label;
	if (map->free_head != 0) {
		label = map->free_head;
		map->free_head = map->values[label - 1];
	} else {
		label = ++map->count;
	}
	++map->live_count;
	map->values[label - 1] = 0;
	map->tuples[label - 1] = tuple;
	if (map->index_addresses)
		ann_tuple_hash_insert(map->hash, map->hash_capacity,
				      tuple, label);
	return label;
}

const void *
ann_tuple_map_get(const struct ann_tuple_map *map, uint64_t label)
{
	return label == 0 || label > map->count ? NULL :
	       map->tuples[label - 1];
}

/** Link an occupied slot into the free list. */
static void
ann_tuple_map_recycle(struct ann_tuple_map *map, uint32_t label)
{
	map->tuples[label - 1] = NULL;
	map->values[label - 1] = map->free_head;
	map->free_head = label;
	--map->live_count;
}

void
ann_tuple_map_release_label(struct ann_tuple_map *map, uint32_t label)
{
	assert(!map->index_addresses && ann_tuple_map_get(map, label) != NULL);
	ann_tuple_map_recycle(map, label);
}

uint64_t
ann_tuple_map_remove(struct ann_tuple_map *map, const void *tuple)
{
	assert(map->index_addresses);
	size_t hole = ann_tuple_map_lookup(map, tuple);
	if (hole == SIZE_MAX)
		return 0;
	uint32_t label = map->hash[hole];
	ann_tuple_map_recycle(map, label);

	size_t mask = map->hash_capacity - 1;
	for (size_t at = (hole + 1) & mask; map->hash[at] != 0;
	     at = (at + 1) & mask) {
		uint32_t moved = map->hash[at];
		size_t home = ann_tuple_hash(map->tuples[moved - 1]) & mask;
		/* Move the entry if its probe path passes through the hole. */
		if (((hole - home) & mask) < ((at - home) & mask)) {
			map->hash[hole] = moved;
			hole = at;
		}
	}
	map->hash[hole] = 0;
	return label;
}
