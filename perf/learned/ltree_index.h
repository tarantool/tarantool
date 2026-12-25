/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "bps_index.h"
#include "learned.h"

#include "salad/learned_tree.h"

static const int LTREE_DEFAULT_BLOCK_SIZE = 2048;

/** learned_tree with the interface and the extents of BpsIndex. */
class LtreeIndex {
public:
	explicit LtreeIndex(int block_size)
	{
		if (block_size < 256 || block_size > (int)BPS_EXTENT_SIZE ||
		    (block_size & (block_size - 1)) != 0)
			die("the block size must be a power of 2 from 256 to "
			    "%u", BPS_EXTENT_SIZE);
		matras_allocator_create(&allocator, BPS_EXTENT_SIZE,
					bps_extent_alloc, bps_extent_free);
		learned_tree_create(&tree, block_size, &allocator, NULL);
	}

	~LtreeIndex()
	{
		learned_tree_destroy(&tree);
		matras_allocator_destroy(&allocator);
	}

	void
	build(const std::vector<struct rec *> &recs)
	{
		std::vector<uint64_t> keys;
		keys.reserve(recs.size());
		for (struct rec *rec : recs)
			keys.push_back(rec->key);
		if (learned_tree_build(&tree, keys.data(),
				       (void *const *)recs.data(),
				       recs.size()) != 0)
			die("cannot bulk load the learned tree");
	}

	struct rec *
	get(uint64_t key)
	{
		return (struct rec *)learned_tree_find(&tree.head, key);
	}

	struct rec *
	lower_bound(uint64_t key)
	{
		struct learned_tree_iterator it =
			learned_tree_lower_bound(&tree.head, key);
		if (learned_tree_iterator_is_end(&it))
			return NULL;
		return (struct rec *)
			learned_tree_iterator_get(&tree.head, &it, &key);
	}

	uint64_t
	scan(uint64_t key, uint64_t len)
	{
		struct learned_tree_iterator it =
			learned_tree_lower_bound(&tree.head, key);
		uint64_t hash = 0;
		for (uint64_t i = 0; i < len; i++) {
			if (learned_tree_iterator_is_end(&it))
				break;
			hash = scan_hash(hash, (struct rec *)
				learned_tree_iterator_get(&tree.head, &it,
							  &key));
			learned_tree_iterator_next(&tree.head, &it);
		}
		return hash;
	}

	/** Does not visit the keys of the range. */
	uint64_t
	count(uint64_t lo, uint64_t hi)
	{
		return learned_tree_offset(&tree.head, hi) -
		       learned_tree_offset(&tree.head, lo);
	}

	bool
	insert(struct rec *rec)
	{
		void *replaced;
		if (learned_tree_insert(&tree, rec->key, rec, &replaced) != 0)
			die("cannot insert into the learned tree");
		return replaced == NULL;
	}

	bool
	erase(struct rec *rec)
	{
		void *deleted;
		if (learned_tree_delete(&tree, rec->key, &deleted) != 0)
			die("cannot delete from the learned tree");
		return deleted != NULL;
	}

	size_t
	size()
	{
		return tree.head.size;
	}

	size_t
	mem_used()
	{
		return learned_tree_mem_used(&tree);
	}

private:
	/** Allocator of the tree extents. */
	struct matras_allocator allocator;
	/** The tree. */
	struct learned_tree tree;
};
