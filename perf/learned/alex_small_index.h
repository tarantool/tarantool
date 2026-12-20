/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <memory>

#include "alex_index.h"
#include "small_allocator.h"

/** The heap must be created before ALEX and destroyed after it. */
struct SmallHeapHolder {
	/** The heap, it is too big for the stack. */
	std::shared_ptr<SmallHeap> heap{new SmallHeap(QUOTA_MAX)};
};

/** ALEX that takes the memory from small like the memtx tuples do. */
class AlexSmallIndex :
	private SmallHeapHolder,
	public AlexIndexBase<SmallAllocator<std::pair<uint64_t, struct rec *>>> {
public:
	explicit AlexSmallIndex(int max_node_size)
		: AlexIndexBase(max_node_size,
				SmallAllocator<std::pair<uint64_t,
							 struct rec *>>(
					heap.get())) {}

	/** The source of the memory, may outlive the index. */
	std::shared_ptr<SmallHeap>
	small_heap()
	{
		return heap;
	}

	/** Memory taken from the quota, with the fragmentation. */
	size_t
	mem_used()
	{
		return heap->quota_size();
	}
};
