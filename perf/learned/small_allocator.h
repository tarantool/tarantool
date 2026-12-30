/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <new>

#include "small/quota.h"
#include "small/slab_arena.h"
#include "small/slab_cache.h"
#include "small/small.h"

#include "learned.h"

/** The same as MEMTX_SLAB_SIZE. */
static const uint32_t SMALL_HEAP_SLAB_SIZE = 4 * 1024 * 1024;

/**
 * The chain quota - arena - slab cache - small of the memtx tuples, with the
 * default settings of box.cfg.
 */
class SmallHeap {
public:
	explicit SmallHeap(size_t limit)
	{
		quota_init(&quota, limit);
		if (slab_arena_create(&arena, &quota, 0, SMALL_HEAP_SLAB_SIZE,
				      SLAB_ARENA_PRIVATE) != 0)
			die("cannot create the slab arena");
		slab_cache_create(&cache, &arena);
		float actual_factor;
		small_alloc_create(&small, &cache, /*objsize_min=*/16,
				   /*granularity=*/8, /*alloc_factor=*/1.05,
				   &actual_factor);
	}

	~SmallHeap()
	{
		small_alloc_destroy(&small);
		slab_cache_destroy(&cache);
		slab_arena_destroy(&arena);
	}

	SmallHeap(const SmallHeap &) = delete;
	SmallHeap &operator=(const SmallHeap &) = delete;

	/** Returns NULL if the quota is exceeded. */
	void *
	alloc(size_t size)
	{
		if (allocs_left == 0)
			return NULL;
		allocs_left--;
		void *ptr = smalloc(&small, size);
		if (ptr == NULL)
			return NULL;
		live_size += size;
		if (size > small.objsize_max)
			large_size += size;
		return ptr;
	}

	void
	free(void *ptr, size_t size)
	{
		live_size -= size;
		if (size > small.objsize_max)
			large_size -= size;
		smfree(&small, ptr, size);
	}

	/** Memory taken from the quota. */
	size_t
	quota_size() const
	{
		return quota_used(&quota);
	}

	/** Sum of the sizes of the allocated objects. */
	size_t live_size = 0;
	/** The part of them too large for small, it calls malloc for them. */
	size_t large_size = 0;
	/** Number of allocations before they start to fail, for tests. */
	uint64_t allocs_left = UINT64_MAX;

private:
	/** Limit of the memory, like box.cfg.memtx_memory. */
	struct quota quota;
	/** Source of the slabs. */
	struct slab_arena arena;
	/** Cache of the slabs. */
	struct slab_cache cache;
	/** The allocator. */
	struct small_alloc small;
};

/** Adapter of SmallHeap to the allocator interface ALEX expects. */
template<class T>
struct SmallAllocator {
	using value_type = T;
	/** Allocator of another type with the same heap. */
	template<class U>
	struct rebind {
		/** Its type. */
		using other = SmallAllocator<U>;
	};

	explicit SmallAllocator(SmallHeap *heap) : heap(heap) {}

	template<class U>
	SmallAllocator(const SmallAllocator<U> &other) : heap(other.heap) {}

	T *
	allocate(size_t count)
	{
		void *ptr = heap->alloc(count * sizeof(T));
		if (ptr == NULL)
			throw std::bad_alloc();
		return (T *)ptr;
	}

	void
	deallocate(T *ptr, size_t count)
	{
		if (ptr != NULL)
			heap->free(ptr, count * sizeof(T));
	}

	template<class U>
	void
	destroy(U *ptr)
	{
		ptr->~U();
	}

	/** Source of the memory. */
	SmallHeap *heap;
};
