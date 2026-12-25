/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "alex.h"

#include "learned.h"

/** The default of the library. */
static const int ALEX_DEFAULT_NODE_SIZE = 16 * 1024 * 1024;

/** The library needs a node to hold several keys. */
static const int ALEX_MIN_NODE_SIZE = 1024;

/**
 * Restructuring done by the inserts and deletes since the bulk load. Each of
 * the node changes moves all the keys of a node: with the key shifts this is
 * the work an insert could leave for later.
 */
struct restructs {
	/** Data nodes resized with the same model: expanded or contracted. */
	long long node_resizes;
	/** Data nodes expanded with a new model. */
	long long node_retrains;
	/** Data nodes split, downwards or sideways. */
	long long node_splits;
	/** Keys moved by the splits. */
	long long split_keys;
	/** Inner nodes expanded or split. */
	long long inner_changes;
	/** Keys shifted by the inserts to free a slot in a data node. */
	long long key_shifts;
};

/** ALEX with the interface of BpsIndex, the memory comes from Alloc. */
template<class Alloc = std::allocator<std::pair<uint64_t, struct rec *>>>
class AlexIndexBase {
public:
	/**
	 * The node size in bytes limits the cost of a node expansion: it is
	 * done by one insert and would block the TX thread.
	 */
	explicit AlexIndexBase(int max_node_size, const Alloc &alloc = Alloc())
		: tree(alloc)
	{
		if (max_node_size < ALEX_MIN_NODE_SIZE)
			die("ALEX node size must be at least %d",
			    ALEX_MIN_NODE_SIZE);
		tree.set_max_node_size(max_node_size);
	}

	void
	build(const std::vector<struct rec *> &recs)
	{
		std::vector<std::pair<uint64_t, struct rec *>> values;
		values.reserve(recs.size());
		for (struct rec *rec : recs)
			values.emplace_back(rec->key, rec);
		tree.bulk_load(values.data(), values.size());
	}

	struct rec *
	get(uint64_t key)
	{
		struct rec **rec = tree.get_payload(key);
		return rec == NULL ? NULL : *rec;
	}

	struct rec *
	lower_bound(uint64_t key)
	{
		auto it = tree.lower_bound(key);
		return it.is_end() ? NULL : it.payload();
	}

	uint64_t
	scan(uint64_t key, uint64_t len)
	{
		uint64_t hash = 0;
		auto it = tree.lower_bound(key);
		for (uint64_t i = 0; i < len && !it.is_end(); i++, ++it)
			hash = scan_hash(hash, it.payload());
		return hash;
	}

	/** O(n) of the range: ALEX does not store subtree sizes. */
	uint64_t
	count(uint64_t lo, uint64_t hi)
	{
		uint64_t count = 0;
		auto it = tree.lower_bound(lo);
		for (; !it.is_end() && it.key() < hi; ++it)
			count++;
		return count;
	}

	bool
	insert(struct rec *rec)
	{
		return tree.insert(rec->key, rec).second;
	}

	bool
	erase(struct rec *rec)
	{
		return tree.erase_one(rec->key) == 1;
	}

	size_t
	size()
	{
		return tree.size();
	}

	size_t
	mem_used()
	{
		return tree.model_size() + tree.data_size();
	}

	/** Reads the counters the library keeps anyway, takes no time. */
	void
	restructs(struct restructs *r)
	{
		const auto &s = tree.get_stats();
		/*
		 * The resizes and shifts of a node reach the stats when it is
		 * replaced or reset.
		 */
		r->node_resizes = s.num_expand_and_scales;
		r->key_shifts = s.num_shifts;
		for (auto *leaf = tree.begin().cur_leaf_; leaf != NULL;
		     leaf = leaf->next_leaf_) {
			r->node_resizes += leaf->num_resizes_;
			r->key_shifts += leaf->num_shifts_;
		}
		r->node_retrains = s.num_expand_and_retrains;
		r->node_splits = s.num_downward_splits + s.num_sideways_splits;
		r->split_keys = s.num_downward_split_keys +
				s.num_sideways_split_keys;
		r->inner_changes = s.num_model_node_expansions +
				   s.num_model_node_splits;
	}

private:
	/** Unique keys, the payload is a record. */
	alex::Alex<uint64_t, struct rec *, alex::AlexCompare, Alloc, false>
		tree;
};

/** ALEX that takes the memory from malloc. */
using AlexIndex = AlexIndexBase<>;
