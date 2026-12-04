/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2025, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#include "index.h"

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

/**
 * A logical entry in a memtx index.
 *
 * A tuple identifies an entry in a regular index. A multikey or functional
 * index may contain several entries for the same tuple, so the key data is
 * part of the entry identity there. The key data is meaningful only together
 * with the index whose operation produced the entry.
 */
struct memtx_index_entry {
	/** Tuple stored in the index, or NULL for an absent entry. */
	struct tuple *tuple;
	/**
	 * Index-specific entry discriminator. It is the multikey array position
	 * for a multikey index and a referenced functional-key tuple for a
	 * functional index. Regular entries crossing the generic memtx-index
	 * API must keep HINT_NONE; index implementations that need comparison
	 * hints compute them locally.
	 */
	hint_t key_data;
};

/** An absent index entry. */
static const struct memtx_index_entry memtx_index_entry_null = {
	.tuple = NULL,
	.key_data = HINT_NONE,
};

/**
 * One entry in a replace-result list.
 *
 * Replace-result records are allocated on the fiber region. The entry may be
 * null when the corresponding logical replace step has no value of this kind.
 * A non-null functional key in the key data is referenced while stored in a
 * result and must be released by rollback or result cleanup.
 */
struct memtx_index_replace_result {
	/** Replaced entry for this position in the replace-result list. */
	struct memtx_index_entry replaced;
	/** Successor entry for this position in the replace-result list. */
	struct memtx_index_entry successor;
	/** Inserted entry for this position in the replace-result list. */
	struct memtx_index_entry inserted;
	/** Link in the replace-result list. */
	struct rlist link;
};

/** Virtual function table for memtx-specific index operations. */
struct memtx_index_vtab {
	/** Base index virtual table for common index operations. */
	struct index_vtab base;
	/**
	 * Same as get(), but returns a tuple as it is stored in the index,
	 * without decompression, blessing, or space upgrade.
	 *
	 * @param is_rw - if true, the call is for a write statement and MVCC
	 *  clarification uses read-write semantics (sees prepared statements
	 *  regardless of isolation level), otherwise clarification respects
	 *  the read transaction's isolation level.
	 */
	int (*get_internal)(struct index *index, const char *key,
			    uint32_t part_count, struct tuple **result,
			    bool is_rw);
	/** Replace a tuple and record its index changes. */
	int (*replace)(struct index *index, struct tuple *old_tuple,
		       struct tuple *new_tuple, struct tuple *source,
		       enum dup_replace_mode mode, struct rlist *results);
	/**
	 * Insert one physical index entry, replacing a duplicate if allowed.
	 *
	 * @param new_entry - its tuple must not be NULL.
	 * @param mode - @sa dup_replace_mode description
	 * @param result - here the replaced entry is placed.
	 * @param successor - if the index supports ordering, then in case of
	 *  insert (!) here the successor entry is returned. In other words,
	 *  here will be stored the entry, before which new entry is inserted.
	 *
	 * NB: do not use the same object for @a result and @a successor - they
	 *     are different returned values and implementation can rely on it.
	 */
	int (*replace_entry)(struct index *index,
			     struct tuple *old_tuple,
			     struct memtx_index_entry new_entry,
			     enum dup_replace_mode mode,
			     struct memtx_index_entry *result,
			     struct memtx_index_entry *successor);
	/**
	 * Delete one exact physical index entry and return the removed entry.
	 *
	 * @param result - here the deleted entry is placed.
	 */
	int (*delete_entry)(struct index *index, struct memtx_index_entry entry,
			    struct memtx_index_entry *result);
	/**
	 * Two-phase index creation: begin building, add tuples, finish.
	 */
	void (*begin_build)(struct index *index);
	/**
	 * Optional hint, given to the index, about
	 * the total size of the index. Called after
	 * begin_build().
	 */
	int (*reserve)(struct index *index, uint32_t size_hint);
	/** Add one tuple for index build. */
	int (*build_next)(struct index *index, struct tuple *tuple);
	/** Finish index build. */
	void (*end_build)(struct index *index);
};

static inline int
memtx_index_get_internal(struct index *index, const char *key,
			 uint32_t part_count, struct tuple **result,
			 bool is_rw)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	return vtab->get_internal(index, key, part_count, result, is_rw);
}

/**
 * Replace a tuple using @a source as the previous version, if known.
 * With MVCC, a secondary index can reuse data from this version even
 * when @a old_tuple is NULL because other readers still need it.
 */
static inline int
memtx_index_replace_with_source(struct index *index, struct tuple *old_tuple,
				struct tuple *new_tuple, struct tuple *source,
				enum dup_replace_mode mode,
				struct rlist *results)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	return vtab->replace(index, old_tuple, new_tuple, source, mode,
			     results);
}

/**
 * Replace a tuple in the index.
 *
 * If a non-null result set is passed and the replace succeeds, it is allocated
 * on the fiber region and remains valid until the caller truncates it. The
 * caller must then either clean up or roll back the result set before
 * truncating the region.
 */
static inline int
memtx_index_replace(struct index *index, struct tuple *old_tuple,
		    struct tuple *new_tuple, enum dup_replace_mode mode,
		    struct rlist *results)
{
	return memtx_index_replace_with_source(index, old_tuple, new_tuple,
					       old_tuple, mode, results);
}

/**
 * Cleanup a replace-result list after a successful `replace`.
 */
void
memtx_index_replace_results_cleanup(struct index *index, struct rlist *results);

/**
 * Rollback every complete step of a replace-result set.
 *
 * Handles both the complete prefix left by a failed replace and all steps of a
 * successful replace being reverted.
 */
void
memtx_index_replace_rollback(struct index *index, struct rlist *results);

/**
 * Rebind one exact logical index entry to another one.
 *
 * This wrapper must be used when the full old and new entry identities,
 * including multikey positions or functional keys, are available to the
 * caller. A null new entry represents deletion.
 *
 * For a functional index, the index takes a reference to the key of the new
 * entry and releases its reference to the key of the removed entry. The
 * references held by the caller are not affected.
 */
int
memtx_index_replace_entry(struct index *index,
			  struct memtx_index_entry old_entry,
			  struct memtx_index_entry new_entry,
			  enum dup_replace_mode mode,
			  struct tuple **result);

static inline void
memtx_index_begin_build(struct index *index)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	vtab->begin_build(index);
}

static inline int
memtx_index_reserve(struct index *index, uint32_t size_hint)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	return vtab->reserve(index, size_hint);
}

static inline int
memtx_index_build_next(struct index *index, struct tuple *tuple)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	return vtab->build_next(index, tuple);
}

static inline void
memtx_index_end_build(struct index *index)
{
	struct memtx_index_vtab *vtab = (struct memtx_index_vtab *)index->vtab;
	vtab->end_build(index);
}

int
generic_memtx_index_get_internal(struct index *index, const char *key,
				 uint32_t part_count, struct tuple **result,
				 bool is_rw);

/** Replace all entries generated by the old and new tuples. */
int
generic_memtx_index_replace(struct index *index, struct tuple *old_tuple,
			    struct tuple *new_tuple, struct tuple *source,
			    enum dup_replace_mode mode, struct rlist *results);

/** No-op stub for the `begin_build` operation. */
void
generic_memtx_index_begin_build(struct index *index);

/** No-op stub for the `reserve` operation. */
int
generic_memtx_index_reserve(struct index *index, uint32_t size_hint);

/**
 * Generic implementation of the `build_next` operation: reserves space in the
 * index and inserts the tuple into the index.
 */
int
generic_memtx_index_build_next(struct index *index, struct tuple *tuple);

/** No-op stub for the `end_build` operation. */
void
generic_memtx_index_end_build(struct index *index);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
