/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "small/matras.h"

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

/**
 * Learned tree: an ordered map of unique uint64 keys to pointers.
 *
 * It is a B+-tree with big blocks of a fixed size allocated from matras. Each
 * block has a linear model "position = slope * (key - base) + intercept"
 * trained on its own keys. A search in a block starts from the predicted
 * position and gallops to the right one, so a bad model makes the search
 * slower, up to O(log(block capacity)), but never wrong.
 *
 * Because the blocks belong to matras, the memory comes by extents of a fixed
 * size, read views are copy-on-write, and everything an update may need is
 * reserved in advance: it either succeeds or changes nothing.
 *
 * The size of a block bounds the work of one insert: it moves at most two
 * blocks of keys per level.
 */

/** Identifier of a block in matras. */
typedef uint32_t learned_tree_id_t;

enum {
	/** Offset of the keys in a block, a cache line. */
	LEARNED_TREE_HEADER_SIZE = 64,
	/** Limit of the tree height, unreachable with 32-bit block ids. */
	LEARNED_TREE_HEIGHT_MAX = 16,
	/** A model is renewed when 1/16 of the keys changed. */
	LEARNED_TREE_RETRAIN_SHIFT = 4,
};

/** Absent block. */
static const learned_tree_id_t LEARNED_TREE_NIL = UINT32_MAX;

/**
 * Block of the tree. The header is followed by the arrays of the size
 * learned_tree_view::capacity: the keys and then the values in a leaf, the
 * keys, the child ids and the child cardinalities in an inner block. The key
 * of a child is a lower bound of the keys in it.
 */
struct learned_tree_block {
	/** Number of keys. */
	uint32_t count;
	/** Number of keys at the time the model was trained. */
	uint32_t trained_count;
	/** Next leaf. Next free block if the block is free. */
	learned_tree_id_t next;
	/** Previous leaf. */
	learned_tree_id_t prev;
	/** The key the model counts from. */
	uint64_t base;
	/** Slope of the model. */
	double slope;
	/** Position predicted for the base. */
	double intercept;
};

/** Read-only state of the tree, either the current one or a read view. */
struct learned_tree_view {
	/** Storage of the blocks. */
	struct matras *matras;
	/** View of the storage. */
	struct matras_view matras_view;
	/** Root block. */
	learned_tree_id_t root;
	/** Number of levels, at least 1. */
	uint32_t height;
	/** Maximal number of keys in a block. */
	uint32_t capacity;
	/** Number of keys in the tree. */
	size_t size;
};

/** The tree. */
struct learned_tree {
	/** Current state, can be passed to the read functions. */
	struct learned_tree_view head;
	/** Storage of the blocks. */
	struct matras matras;
	/** List of free blocks. */
	learned_tree_id_t free_head;
	/** Length of the list of free blocks. */
	uint32_t free_count;
};

/** Position in the tree. Any update of the tree makes it invalid. */
struct learned_tree_iterator {
	/** Leaf, LEARNED_TREE_NIL at the end of the tree. */
	learned_tree_id_t leaf;
	/** Position in the leaf. */
	uint32_t pos;
};

/** One level of the path from the root to a leaf. */
struct learned_tree_path_elem {
	/** Block id. */
	learned_tree_id_t id;
	/** Position of the next block of the path in this one. */
	uint32_t pos;
	/** The block, writable if the path was touched. */
	struct learned_tree_block *block;
};

/* {{{ Blocks */

static inline struct learned_tree_block *
learned_tree_block(const struct learned_tree_view *view, learned_tree_id_t id)
{
	return (struct learned_tree_block *)
		matras_view_get(view->matras, &view->matras_view, id);
}

static inline uint64_t *
learned_tree_keys(const struct learned_tree_block *block)
{
	return (uint64_t *)((char *)block + LEARNED_TREE_HEADER_SIZE);
}

static inline void **
learned_tree_values(const struct learned_tree_view *view,
		    const struct learned_tree_block *block)
{
	return (void **)(learned_tree_keys(block) + view->capacity);
}

static inline learned_tree_id_t *
learned_tree_children(const struct learned_tree_view *view,
		      const struct learned_tree_block *block)
{
	return (learned_tree_id_t *)(learned_tree_keys(block) +
				     view->capacity);
}

static inline uint32_t *
learned_tree_cards(const struct learned_tree_view *view,
		   const struct learned_tree_block *block)
{
	return learned_tree_children(view, block) + view->capacity;
}

/**
 * Distance from the base of the model. The difference of integers is exact,
 * unlike the difference of keys converted to double. It is halved to fit into
 * int64, which is cheaper to convert.
 */
static inline double
learned_tree_distance(uint64_t key, uint64_t base)
{
	return key <= base ? 0 : (double)(int64_t)((key - base) >> 1);
}

/** Fits the model of the block to its keys by least squares. */
static inline void
learned_tree_train(struct learned_tree_block *block)
{
	const uint64_t *keys = learned_tree_keys(block);
	uint32_t count = block->count;
	block->trained_count = count;
	block->slope = 0;
	block->intercept = 0;
	if (count == 0)
		return;
	uint64_t base = keys[0];
	block->base = base;
	double x_sum = 0;
	for (uint32_t i = 0; i < count; i++)
		x_sum += learned_tree_distance(keys[i], base);
	double x_mean = x_sum / count;
	double y_mean = (count - 1) / 2.0;
	double cov = 0, var = 0;
	for (uint32_t i = 0; i < count; i++) {
		double dx = learned_tree_distance(keys[i], base) - x_mean;
		cov += dx * (i - y_mean);
		var += dx * dx;
	}
	if (var > 0)
		block->slope = cov / var;
	block->intercept = y_mean - block->slope * x_mean;
}

/** Renews the model if the block has changed enough. */
static inline void
learned_tree_retrain(struct learned_tree_block *block)
{
	uint32_t count = block->count, trained = block->trained_count;
	uint32_t diff = count > trained ? count - trained : trained - count;
	if (diff > trained >> LEARNED_TREE_RETRAIN_SHIFT)
		learned_tree_train(block);
}

/** Position of the first key >= the given one in the block. */
static inline uint32_t
learned_tree_block_search(const struct learned_tree_block *block, uint64_t key)
{
	const uint64_t *keys = learned_tree_keys(block);
	uint32_t count = block->count;
	if (count == 0)
		return 0;
	double guess = block->intercept +
		       block->slope * learned_tree_distance(key, block->base);
	uint32_t pos = guess <= 0 ? 0 :
		       guess >= count ? count - 1 : (uint32_t)guess;
	/* The answer is in [lo, hi]. */
	uint32_t lo, hi, step = 1;
	if (keys[pos] < key) {
		lo = hi = pos + 1;
		while (hi < count && keys[hi] < key) {
			lo = hi + 1;
			hi += step;
			step *= 2;
		}
		if (hi > count)
			hi = count;
	} else {
		lo = hi = pos;
		while (lo > 0 && keys[lo - 1] >= key) {
			hi = lo - 1;
			lo = lo > step ? lo - step : 0;
			step *= 2;
		}
	}
	while (lo < hi) {
		uint32_t mid = (lo + hi) / 2;
		if (keys[mid] < key)
			lo = mid + 1;
		else
			hi = mid;
	}
	return lo;
}

/** Position of the child of the inner block where the key belongs. */
static inline uint32_t
learned_tree_child_search(const struct learned_tree_block *block, uint64_t key)
{
	uint32_t pos = learned_tree_block_search(block, key);
	if (pos < block->count && learned_tree_keys(block)[pos] == key)
		return pos;
	return pos > 0 ? pos - 1 : 0;
}

/* }}} */

/* {{{ Reading */

/** Leaf where the key belongs. */
static inline learned_tree_id_t
learned_tree_find_leaf(const struct learned_tree_view *view, uint64_t key)
{
	learned_tree_id_t id = view->root;
	for (uint32_t level = view->height - 1; level > 0; level--) {
		struct learned_tree_block *block = learned_tree_block(view, id);
		uint32_t pos = learned_tree_child_search(block, key);
		id = learned_tree_children(view, block)[pos];
	}
	return id;
}

/** Finds the value of the key, NULL if there is none. */
static inline void *
learned_tree_find(const struct learned_tree_view *view, uint64_t key)
{
	if (view->height == 0)
		return NULL;
	struct learned_tree_block *leaf =
		learned_tree_block(view, learned_tree_find_leaf(view, key));
	uint32_t pos = learned_tree_block_search(leaf, key);
	if (pos == leaf->count || learned_tree_keys(leaf)[pos] != key)
		return NULL;
	return learned_tree_values(view, leaf)[pos];
}

/** Moves a position past the end of a leaf to the next leaf. */
static inline void
learned_tree_iterator_fix(const struct learned_tree_view *view,
			  struct learned_tree_iterator *it)
{
	while (it->leaf != LEARNED_TREE_NIL) {
		struct learned_tree_block *leaf =
			learned_tree_block(view, it->leaf);
		if (it->pos < leaf->count)
			break;
		it->leaf = leaf->next;
		it->pos = 0;
	}
}

/** Position of the first key >= the given one. */
static inline struct learned_tree_iterator
learned_tree_lower_bound(const struct learned_tree_view *view, uint64_t key)
{
	struct learned_tree_iterator it = {LEARNED_TREE_NIL, 0};
	if (view->height == 0)
		return it;
	it.leaf = learned_tree_find_leaf(view, key);
	it.pos = learned_tree_block_search(learned_tree_block(view, it.leaf),
					   key);
	learned_tree_iterator_fix(view, &it);
	return it;
}

static inline bool
learned_tree_iterator_is_end(const struct learned_tree_iterator *it)
{
	return it->leaf == LEARNED_TREE_NIL;
}

/** Gets the key and the value the iterator points to. */
static inline void *
learned_tree_iterator_get(const struct learned_tree_view *view,
			  const struct learned_tree_iterator *it,
			  uint64_t *key)
{
	struct learned_tree_block *leaf = learned_tree_block(view, it->leaf);
	*key = learned_tree_keys(leaf)[it->pos];
	return learned_tree_values(view, leaf)[it->pos];
}

static inline void
learned_tree_iterator_next(const struct learned_tree_view *view,
			   struct learned_tree_iterator *it)
{
	it->pos++;
	learned_tree_iterator_fix(view, it);
}

/** Moves the iterator back, to the end of the tree from the first key. */
static inline void
learned_tree_iterator_prev(const struct learned_tree_view *view,
			   struct learned_tree_iterator *it)
{
	if (it->pos > 0) {
		it->pos--;
		return;
	}
	it->leaf = learned_tree_block(view, it->leaf)->prev;
	if (it->leaf != LEARNED_TREE_NIL)
		it->pos = learned_tree_block(view, it->leaf)->count - 1;
}

/** Number of the keys < the given one, does not visit them. */
static inline size_t
learned_tree_offset(const struct learned_tree_view *view, uint64_t key)
{
	if (view->height == 0)
		return 0;
	size_t offset = 0;
	learned_tree_id_t id = view->root;
	for (uint32_t level = view->height - 1; level > 0; level--) {
		struct learned_tree_block *block = learned_tree_block(view, id);
		uint32_t pos = learned_tree_child_search(block, key);
		const uint32_t *cards = learned_tree_cards(view, block);
		for (uint32_t i = 0; i < pos; i++)
			offset += cards[i];
		id = learned_tree_children(view, block)[pos];
	}
	return offset + learned_tree_block_search(learned_tree_block(view, id),
						  key);
}

/* }}} */

/* {{{ Creation and destruction */

/**
 * Creates an empty tree. The block size is a power of two, at least 256 and
 * at most the extent size of the allocator. No memory is allocated until the
 * first update. The stats may be NULL.
 */
static inline void
learned_tree_create(struct learned_tree *tree, uint32_t block_size,
		    struct matras_allocator *allocator,
		    struct matras_stats *stats)
{
	assert(block_size >= 256 && block_size <= allocator->extent_size);
	assert(sizeof(struct learned_tree_block) <= LEARNED_TREE_HEADER_SIZE);
	matras_create(&tree->matras, block_size, allocator, stats);
	tree->head.matras = &tree->matras;
	matras_head_read_view(&tree->head.matras_view);
	tree->head.root = LEARNED_TREE_NIL;
	tree->head.height = 0;
	tree->head.capacity = (block_size - LEARNED_TREE_HEADER_SIZE) /
			      (sizeof(uint64_t) + sizeof(void *));
	tree->head.size = 0;
	tree->free_head = LEARNED_TREE_NIL;
	tree->free_count = 0;
}

/** Frees the tree. Its read views must be destroyed before. */
static inline void
learned_tree_destroy(struct learned_tree *tree)
{
	matras_destroy(&tree->matras);
}

/** Memory used by the tree, with the copies made for the read views. */
static inline size_t
learned_tree_mem_used(const struct learned_tree *tree)
{
	return (size_t)matras_extent_count(&tree->matras) *
	       tree->matras.extent_size;
}

/** Creates a read view. It stays the same when the tree changes. */
static inline void
learned_tree_view_create(struct learned_tree_view *view,
			 struct learned_tree *tree)
{
	*view = tree->head;
	matras_create_read_view(&tree->matras, &view->matras_view);
}

static inline void
learned_tree_view_destroy(struct learned_tree_view *view)
{
	matras_destroy_read_view(view->matras, &view->matras_view);
}

/* }}} */

/* {{{ Block allocation */

static inline struct learned_tree_block *
learned_tree_touch(struct learned_tree *tree, learned_tree_id_t id)
{
	return (struct learned_tree_block *)matras_touch(&tree->matras, id);
}

/** Frees a writable block. */
static inline void
learned_tree_block_free(struct learned_tree *tree,
			struct learned_tree_block *block, learned_tree_id_t id)
{
	block->count = 0;
	block->next = tree->free_head;
	tree->free_head = id;
	tree->free_count++;
}

/** Takes a reserved block. */
static inline struct learned_tree_block *
learned_tree_block_new(struct learned_tree *tree, learned_tree_id_t *id)
{
	assert(tree->free_count > 0);
	*id = tree->free_head;
	struct learned_tree_block *block = learned_tree_touch(tree, *id);
	assert(block != NULL);
	tree->free_head = block->next;
	tree->free_count--;
	block->count = 0;
	block->trained_count = 0;
	block->next = LEARNED_TREE_NIL;
	block->prev = LEARNED_TREE_NIL;
	return block;
}

/**
 * Gets all the memory one update may need. Returns 0 on success, -1 if there
 * is no memory, the content of the tree does not change then.
 */
static inline int
learned_tree_reserve(struct learned_tree *tree)
{
	/* One block per level for the splits and a new root. */
	uint32_t new_blocks = tree->head.height + 1;
	while (tree->free_count < new_blocks) {
		matras_id_t id;
		struct learned_tree_block *block = (struct learned_tree_block *)
			matras_alloc(&tree->matras, &id);
		if (block == NULL)
			return -1;
		learned_tree_block_free(tree, block, id);
	}
	/*
	 * On each level: the block of the path, its sibling and the leaf after
	 * them, plus the new blocks.
	 */
	return matras_touch_reserve(&tree->matras,
				    3 * tree->head.height + new_blocks);
}

/* }}} */

/* {{{ Update */

/** Moves count keys with their data between or inside writable blocks. */
static inline void
learned_tree_move(const struct learned_tree_view *view, bool is_leaf,
		  struct learned_tree_block *dst, uint32_t dst_pos,
		  struct learned_tree_block *src, uint32_t src_pos,
		  uint32_t count)
{
	memmove(learned_tree_keys(dst) + dst_pos,
		learned_tree_keys(src) + src_pos, count * sizeof(uint64_t));
	if (is_leaf) {
		memmove(learned_tree_values(view, dst) + dst_pos,
			learned_tree_values(view, src) + src_pos,
			count * sizeof(void *));
		return;
	}
	memmove(learned_tree_children(view, dst) + dst_pos,
		learned_tree_children(view, src) + src_pos,
		count * sizeof(learned_tree_id_t));
	memmove(learned_tree_cards(view, dst) + dst_pos,
		learned_tree_cards(view, src) + src_pos,
		count * sizeof(uint32_t));
}

/** Number of the tree keys under count keys of the block. */
static inline uint32_t
learned_tree_card(const struct learned_tree_view *view, bool is_leaf,
		  const struct learned_tree_block *block, uint32_t pos,
		  uint32_t count)
{
	if (is_leaf)
		return count;
	const uint32_t *cards = learned_tree_cards(view, block);
	uint32_t sum = 0;
	for (uint32_t i = pos; i < pos + count; i++)
		sum += cards[i];
	return sum;
}

/**
 * Moves count keys from the end of the left child to the beginning of the
 * right one or back if count is negative. The blocks are neighbors, writable,
 * the left one is at the position pos of the parent.
 */
static inline void
learned_tree_shift(const struct learned_tree_view *view, bool is_leaf,
		   struct learned_tree_block *parent, uint32_t pos,
		   struct learned_tree_block *left,
		   struct learned_tree_block *right, int32_t count)
{
	uint32_t *cards = learned_tree_cards(view, parent);
	if (count > 0) {
		uint32_t n = count;
		uint32_t card = learned_tree_card(view, is_leaf, left,
						  left->count - n, n);
		learned_tree_move(view, is_leaf, right, n, right, 0,
				  right->count);
		learned_tree_move(view, is_leaf, right, 0, left,
				  left->count - n, n);
		left->count -= n;
		right->count += n;
		cards[pos] -= card;
		cards[pos + 1] += card;
	} else {
		uint32_t n = -count;
		uint32_t card = learned_tree_card(view, is_leaf, right, 0, n);
		learned_tree_move(view, is_leaf, left, left->count, right, 0,
				  n);
		learned_tree_move(view, is_leaf, right, 0, right, n,
				  right->count - n);
		left->count += n;
		right->count -= n;
		cards[pos] += card;
		cards[pos + 1] -= card;
	}
	if (right->count > 0)
		learned_tree_keys(parent)[pos + 1] =
			learned_tree_keys(right)[0];
	learned_tree_train(left);
	learned_tree_train(right);
}

/**
 * Collects the path to the leaf of the key, path[0] is the leaf. Makes the
 * blocks writable if asked, the memory must be reserved then.
 */
static inline void
learned_tree_collect_path(struct learned_tree *tree, uint64_t key,
			  struct learned_tree_path_elem *path)
{
	struct learned_tree_view *view = &tree->head;
	learned_tree_id_t id = view->root;
	for (int level = view->height - 1; level >= 0; level--) {
		struct learned_tree_block *block = learned_tree_block(view, id);
		path[level].id = id;
		path[level].block = block;
		path[level].pos = 0;
		if (level == 0)
			break;
		path[level].pos = learned_tree_child_search(block, key);
		id = learned_tree_children(view, block)[path[level].pos];
	}
}

static inline void
learned_tree_touch_path(struct learned_tree *tree,
			struct learned_tree_path_elem *path)
{
	for (uint32_t level = 0; level < tree->head.height; level++)
		path[level].block = learned_tree_touch(tree, path[level].id);
}

/** Puts a root above the current one. */
static inline void
learned_tree_grow(struct learned_tree *tree,
		  struct learned_tree_path_elem *path)
{
	struct learned_tree_view *view = &tree->head;
	assert(view->height < LEARNED_TREE_HEIGHT_MAX);
	struct learned_tree_path_elem *root = &path[view->height];
	root->block = learned_tree_block_new(tree, &root->id);
	root->pos = 0;
	root->block->count = 1;
	learned_tree_keys(root->block)[0] =
		learned_tree_keys(path[view->height - 1].block)[0];
	learned_tree_children(view, root->block)[0] = view->root;
	learned_tree_cards(view, root->block)[0] = view->size;
	learned_tree_train(root->block);
	view->root = root->id;
	view->height++;
}

/**
 * Tries to free space in the full leaf of the path by moving a part of it to a
 * neighbor. Corrects the path if the key belongs to the neighbor now.
 */
static inline bool
learned_tree_balance_full_leaf(struct learned_tree *tree,
			       struct learned_tree_path_elem *path,
			       uint64_t key)
{
	struct learned_tree_view *view = &tree->head;
	struct learned_tree_block *leaf = path[0].block;
	struct learned_tree_block *parent = path[1].block;
	uint32_t pos = path[1].pos;
	/* Both leaves must have a place for a key after the move. */
	uint32_t gap = view->capacity / 8;
	uint32_t max_count = view->capacity - (gap > 2 ? gap : 2);
	learned_tree_id_t *children = learned_tree_children(view, parent);
	uint64_t *seps = learned_tree_keys(parent);
	if (pos + 1 < parent->count &&
	    learned_tree_block(view, children[pos + 1])->count <= max_count) {
		learned_tree_id_t id = children[pos + 1];
		struct learned_tree_block *right = learned_tree_touch(tree, id);
		learned_tree_shift(view, true, parent, pos, leaf, right,
				   (leaf->count - right->count + 1) / 2);
		if (key >= seps[pos + 1]) {
			path[0].id = id;
			path[0].block = right;
			path[1].pos++;
		}
		return true;
	}
	if (pos > 0 &&
	    learned_tree_block(view, children[pos - 1])->count <= max_count) {
		learned_tree_id_t id = children[pos - 1];
		struct learned_tree_block *left = learned_tree_touch(tree, id);
		learned_tree_shift(view, true, parent, pos - 1, left, leaf,
				   -(int32_t)((leaf->count - left->count + 1) /
					      2));
		if (key < seps[pos]) {
			path[0].id = id;
			path[0].block = left;
			path[1].pos--;
		}
		return true;
	}
	return false;
}

/**
 * Splits the full block of the path and corrects the path to lead to the half
 * the key belongs to.
 */
static inline void
learned_tree_split(struct learned_tree *tree,
		   struct learned_tree_path_elem *path, uint32_t level,
		   uint64_t key, bool is_append)
{
	struct learned_tree_view *view = &tree->head;
	if (level + 1 == view->height)
		learned_tree_grow(tree, path);
	else if (path[level + 1].block->count == view->capacity)
		learned_tree_split(tree, path, level + 1, key, is_append);

	bool is_leaf = level == 0;
	struct learned_tree_block *left = path[level].block;
	learned_tree_id_t right_id;
	struct learned_tree_block *right =
		learned_tree_block_new(tree, &right_id);
	/*
	 * Keep the blocks full if the keys come in the ascending order. An
	 * inner block must have at least two children to merge them.
	 */
	uint32_t n = !is_append ? left->count / 2 : is_leaf ? 0 : 2;
	uint32_t card = learned_tree_card(view, is_leaf, left, left->count - n,
					  n);
	learned_tree_move(view, is_leaf, right, 0, left, left->count - n, n);
	left->count -= n;
	right->count = n;
	learned_tree_train(left);
	learned_tree_train(right);
	if (is_leaf) {
		right->prev = path[level].id;
		right->next = left->next;
		left->next = right_id;
		if (right->next != LEARNED_TREE_NIL)
			learned_tree_touch(tree, right->next)->prev = right_id;
	}

	struct learned_tree_block *parent = path[level + 1].block;
	uint32_t pos = path[level + 1].pos;
	learned_tree_move(view, false, parent, pos + 2, parent, pos + 1,
			  parent->count - pos - 1);
	uint64_t sep = n > 0 ? learned_tree_keys(right)[0] : key;
	learned_tree_keys(parent)[pos + 1] = sep;
	learned_tree_children(view, parent)[pos + 1] = right_id;
	learned_tree_cards(view, parent)[pos] -= card;
	learned_tree_cards(view, parent)[pos + 1] = card;
	parent->count++;
	learned_tree_retrain(parent);

	if (is_leaf ? key >= sep : path[level].pos >= left->count) {
		if (!is_leaf)
			path[level].pos -= left->count;
		path[level].id = right_id;
		path[level].block = right;
		path[level + 1].pos++;
	}
}

/**
 * Inserts the value or replaces the value of the same key, the old one or NULL
 * is returned in the last argument. Returns 0 on success, -1 if there is no
 * memory, the tree does not change then.
 */
static inline int
learned_tree_insert(struct learned_tree *tree, uint64_t key, void *value,
		    void **replaced)
{
	struct learned_tree_view *view = &tree->head;
	*replaced = NULL;
	if (learned_tree_reserve(tree) != 0)
		return -1;
	if (view->height == 0) {
		learned_tree_block_new(tree, &view->root);
		view->height = 1;
	}
	struct learned_tree_path_elem path[LEARNED_TREE_HEIGHT_MAX];
	learned_tree_collect_path(tree, key, path);
	uint32_t pos = learned_tree_block_search(path[0].block, key);
	if (pos < path[0].block->count &&
	    learned_tree_keys(path[0].block)[pos] == key) {
		struct learned_tree_block *leaf =
			learned_tree_touch(tree, path[0].id);
		void **values = learned_tree_values(view, leaf);
		*replaced = values[pos];
		values[pos] = value;
		return 0;
	}
	learned_tree_touch_path(tree, path);
	if (path[0].block->count == view->capacity) {
		bool is_append = pos == view->capacity &&
				 path[0].block->next == LEARNED_TREE_NIL;
		if (is_append || view->height == 1 ||
		    !learned_tree_balance_full_leaf(tree, path, key))
			learned_tree_split(tree, path, 0, key, is_append);
		pos = learned_tree_block_search(path[0].block, key);
	}
	struct learned_tree_block *leaf = path[0].block;
	learned_tree_move(view, true, leaf, pos + 1, leaf, pos,
			  leaf->count - pos);
	learned_tree_keys(leaf)[pos] = key;
	learned_tree_values(view, leaf)[pos] = value;
	leaf->count++;
	learned_tree_retrain(leaf);
	for (uint32_t level = 1; level < view->height; level++) {
		struct learned_tree_block *block = path[level].block;
		learned_tree_cards(view, block)[path[level].pos]++;
		/* A new minimum goes to the first child. */
		if (key < learned_tree_keys(block)[0])
			learned_tree_keys(block)[0] = key;
	}
	view->size++;
	return 0;
}

/**
 * Merges the too empty block of the path with a neighbor or takes some keys
 * from it. Returns true if the parent has lost a child.
 */
static inline bool
learned_tree_fill(struct learned_tree *tree,
		  struct learned_tree_path_elem *path, uint32_t level)
{
	struct learned_tree_view *view = &tree->head;
	bool is_leaf = level == 0;
	struct learned_tree_block *parent = path[level + 1].block;
	learned_tree_id_t *children = learned_tree_children(view, parent);
	/* Position of the left block of the two. */
	uint32_t pos = path[level + 1].pos;
	if (pos + 1 == parent->count)
		pos--;
	struct learned_tree_block *left =
		learned_tree_touch(tree, children[pos]);
	struct learned_tree_block *right =
		learned_tree_touch(tree, children[pos + 1]);
	uint32_t sum = left->count + right->count;
	if (sum > view->capacity - view->capacity / 4) {
		learned_tree_shift(view, is_leaf, parent, pos, left, right,
				   (int32_t)left->count - (int32_t)(sum / 2));
		return false;
	}
	learned_tree_shift(view, is_leaf, parent, pos, left, right,
			   -(int32_t)right->count);
	if (is_leaf) {
		left->next = right->next;
		if (right->next != LEARNED_TREE_NIL)
			learned_tree_touch(tree, right->next)->prev =
				children[pos];
	}
	learned_tree_block_free(tree, right, children[pos + 1]);
	learned_tree_move(view, false, parent, pos + 1, parent, pos + 2,
			  parent->count - pos - 2);
	parent->count--;
	learned_tree_retrain(parent);
	return true;
}

/**
 * Deletes the key, its value or NULL is returned in the last argument. Returns
 * 0 on success, -1 if there is no memory, the tree does not change then.
 */
static inline int
learned_tree_delete(struct learned_tree *tree, uint64_t key, void **deleted)
{
	struct learned_tree_view *view = &tree->head;
	*deleted = NULL;
	if (view->size == 0)
		return 0;
	struct learned_tree_path_elem path[LEARNED_TREE_HEIGHT_MAX];
	learned_tree_collect_path(tree, key, path);
	struct learned_tree_block *leaf = path[0].block;
	uint32_t pos = learned_tree_block_search(leaf, key);
	if (pos == leaf->count || learned_tree_keys(leaf)[pos] != key)
		return 0;
	if (matras_touch_reserve(&tree->matras, 3 * view->height) != 0)
		return -1;
	learned_tree_touch_path(tree, path);
	leaf = path[0].block;
	*deleted = learned_tree_values(view, leaf)[pos];
	learned_tree_move(view, true, leaf, pos, leaf, pos + 1,
			  leaf->count - pos - 1);
	leaf->count--;
	learned_tree_retrain(leaf);
	for (uint32_t level = 1; level < view->height; level++)
		learned_tree_cards(view, path[level].block)[path[level].pos]--;
	view->size--;
	for (uint32_t level = 0; level + 1 < view->height; level++) {
		if (path[level].block->count >= view->capacity / 4 ||
		    !learned_tree_fill(tree, path, level))
			break;
	}
	while (view->height > 1 && path[view->height - 1].block->count == 1) {
		struct learned_tree_path_elem *root = &path[view->height - 1];
		view->root = learned_tree_children(view, root->block)[0];
		learned_tree_block_free(tree, root->block, root->id);
		view->height--;
		path[view->height - 1].id = view->root;
		path[view->height - 1].block =
			learned_tree_touch(tree, view->root);
	}
	return 0;
}

/**
 * Loads the sorted unique keys into an empty tree, the leaves become full.
 * Returns 0 on success, -1 if there is no memory, the tree is empty then.
 */
static inline int
learned_tree_build(struct learned_tree *tree, const uint64_t *keys,
		   void *const *values, size_t size)
{
	struct learned_tree_view *view = &tree->head;
	assert(view->size == 0 && view->height == 0);
	if (size == 0)
		return 0;
	uint32_t capacity = view->capacity;
	/* First key, id and cardinality of the blocks of the last level. */
	size_t level_size = (size + capacity - 1) / capacity;
	uint64_t *seps = (uint64_t *)malloc(level_size * sizeof(*seps));
	learned_tree_id_t *ids = (learned_tree_id_t *)
		malloc(level_size * sizeof(*ids));
	uint32_t *cards = (uint32_t *)malloc(level_size * sizeof(*cards));
	if (seps == NULL || ids == NULL || cards == NULL)
		goto fail;
	size_t src_size;
	src_size = size;
	struct learned_tree_block *prev;
	prev = NULL;
	do {
		bool is_leaf = view->height == 0;
		size_t block_count = (src_size + capacity - 1) / capacity;
		for (size_t i = 0; i < block_count; i++) {
			size_t begin = src_size * i / block_count;
			uint32_t count = src_size * (i + 1) / block_count -
					 begin;
			matras_id_t id;
			struct learned_tree_block *block =
				(struct learned_tree_block *)
				matras_alloc(&tree->matras, &id);
			if (block == NULL)
				goto fail;
			block->count = count;
			block->next = LEARNED_TREE_NIL;
			block->prev = LEARNED_TREE_NIL;
			uint32_t card = count;
			if (is_leaf) {
				memcpy(learned_tree_keys(block), keys + begin,
				       count * sizeof(*keys));
				memcpy(learned_tree_values(view, block),
				       values + begin, count * sizeof(*values));
				if (prev != NULL) {
					prev->next = id;
					block->prev = ids[i - 1];
				}
				prev = block;
			} else {
				memcpy(learned_tree_keys(block), seps + begin,
				       count * sizeof(*seps));
				memcpy(learned_tree_children(view, block),
				       ids + begin, count * sizeof(*ids));
				memcpy(learned_tree_cards(view, block),
				       cards + begin, count * sizeof(*cards));
				card = learned_tree_card(view, false, block, 0,
							 count);
			}
			learned_tree_train(block);
			/* The read part of the arrays is ahead of i. */
			seps[i] = learned_tree_keys(block)[0];
			ids[i] = id;
			cards[i] = card;
		}
		src_size = block_count;
		view->height++;
	} while (src_size > 1);
	view->root = ids[0];
	view->size = size;
	free(seps);
	free(ids);
	free(cards);
	return 0;
fail:
	free(seps);
	free(ids);
	free(cards);
	matras_reset(&tree->matras);
	view->height = 0;
	return -1;
}

/* }}} */

/* {{{ Consistency check */

/** Checks the subtree, returns the number of its keys or -1. */
static inline int64_t
learned_tree_check_block(const struct learned_tree_view *view,
			 learned_tree_id_t id, uint32_t level, uint64_t min,
			 uint64_t max, learned_tree_id_t *prev_leaf)
{
	struct learned_tree_block *block = learned_tree_block(view, id);
	const uint64_t *keys = learned_tree_keys(block);
	uint32_t count = block->count;
	if (count > view->capacity || (count == 0 && view->size > 0) ||
	    (count > 0 && keys[0] < min))
		return -1;
	for (uint32_t i = 0; i < count; i++) {
		if ((i > 0 && keys[i - 1] >= keys[i]) || keys[i] > max)
			return -1;
	}
	if (level == 0) {
		if (block->prev != *prev_leaf)
			return -1;
		if (*prev_leaf != LEARNED_TREE_NIL &&
		    learned_tree_block(view, *prev_leaf)->next != id)
			return -1;
		*prev_leaf = id;
		return count;
	}
	int64_t size = 0;
	for (uint32_t i = 0; i < count; i++) {
		uint64_t child_min = keys[i];
		uint64_t child_max = i + 1 < count ? keys[i + 1] - 1 : max;
		int64_t card = learned_tree_check_block(
			view, learned_tree_children(view, block)[i], level - 1,
			child_min, child_max, prev_leaf);
		if (card < 0 || card != learned_tree_cards(view, block)[i])
			return -1;
		size += card;
	}
	return size;
}

/** Checks the structure of the tree, is slow, for tests. */
static inline bool
learned_tree_check(const struct learned_tree_view *view)
{
	if (view->height == 0)
		return view->size == 0;
	learned_tree_id_t last = LEARNED_TREE_NIL;
	int64_t size = learned_tree_check_block(view, view->root,
						view->height - 1, 0, UINT64_MAX,
						&last);
	return size >= 0 && (size_t)size == view->size &&
	       learned_tree_block(view, last)->next == LEARNED_TREE_NIL;
}

/* }}} */

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
