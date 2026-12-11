/*
 * Copyright 2010-2016, Tarantool AUTHORS, please see AUTHORS file.
 *
 * Redistribution and use in source and binary forms, with or
 * without modification, are permitted provided that the following
 * conditions are met:
 *
 * 1. Redistributions of source code must retain the above
 *    copyright notice, this list of conditions and the
 *    following disclaimer.
 *
 * 2. Redistributions in binary form must reproduce the above
 *    copyright notice, this list of conditions and the following
 *    disclaimer in the documentation and/or other materials
 *    provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY <COPYRIGHT HOLDER> ``AS IS'' AND
 * ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
 * TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL
 * <COPYRIGHT HOLDER> OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT,
 * INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR
 * BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
 * LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF
 * THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF
 * SUCH DAMAGE.
 */
#include "memtx_space.h"
#include "space.h"
#include "space_upgrade.h"
#include "iproto_constants.h"
#include "txn.h"
#include "memtx_tx.h"
#include "tuple.h"
#include "xrow_update.h"
#include "xrow.h"
#include "memtx_hash.h"
#include "memtx_tree.h"
#include "memtx_rtree.h"
#include "memtx_bitset.h"
#include "memtx_vector.h"
#include "memtx_engine.h"
#include "clock.h"
#include "column_mask.h"
#include "sequence.h"
#include "memtx_space_upgrade.h"
#include "memtx_tuple_compression.h"
#include "memtx_sort_data.h"
#include "memtx_index.h"
#include "schema.h"
#include "small/region.h"

/*
 * Yield every 1K tuples while building a new index or checking
 * a space format. In debug mode yield more often for testing
 * purposes.
 *
 * Yields do not happen during recovery. At this point of time
 * iproto aready accepts requests, and yielding would allow them
 * to be proccessed while data is not fully recovered.
 */
#ifdef NDEBUG
enum { MEMTX_DDL_YIELD_LOOPS = 1000 };
#else
enum { MEMTX_DDL_YIELD_LOOPS = 10 };
#endif

/** Graph insertion cost varies with the embedding dimensions and graph. */
static const int64_t vector_build_slice_ns = 1000000;

static void
memtx_space_destroy(struct space *space)
{
	TRASH(space);
	free(space);
}

static size_t
memtx_space_bsize(struct space *space)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	return memtx_space->tuple_stat[TUPLE_ARENA_MEMTX].data_size +
	       memtx_space->tuple_stat[TUPLE_ARENA_MALLOC].data_size;
}

/* {{{ DML */

void
memtx_space_update_tuple_stat(struct space *space, struct tuple *old_tuple,
			      struct tuple *new_tuple)
{
	assert(space->vtab->destroy == &memtx_space_destroy);
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct tuple_info info, *stat;

	if (new_tuple != NULL) {
		tuple_info(new_tuple, &info);

		assert(info.arena_type == TUPLE_ARENA_MEMTX ||
		       info.arena_type == TUPLE_ARENA_MALLOC);
		stat = &memtx_space->tuple_stat[info.arena_type];

		stat->data_size += info.data_size;
		stat->header_size += info.header_size;
		stat->field_map_size += info.field_map_size;
		stat->waste_size += info.waste_size;
	}

	if (old_tuple != NULL) {
		tuple_info(old_tuple, &info);

		assert(info.arena_type == TUPLE_ARENA_MEMTX ||
		       info.arena_type == TUPLE_ARENA_MALLOC);
		stat = &memtx_space->tuple_stat[info.arena_type];

		assert(stat->data_size >= info.data_size);
		assert(stat->header_size >= info.header_size);
		assert(stat->field_map_size >= info.field_map_size);
		assert(stat->waste_size >= info.waste_size);

		stat->data_size -= info.data_size;
		stat->header_size -= info.header_size;
		stat->field_map_size -= info.field_map_size;
		stat->waste_size -= info.waste_size;
	}
}

/**
 * A version of space_replace for a space which has
 * no indexes (is not yet fully built).
 */
int
memtx_space_replace_no_keys(struct space *space, struct tuple *old_tuple,
			    struct tuple *new_tuple,
			    enum dup_replace_mode mode, struct tuple **result)
{
	(void)old_tuple;
	(void)new_tuple;
	(void)mode;
	(void)result;
	struct index *index = index_find(space, 0);
	assert(index == NULL); /* not reached. */
	(void) index;
	return -1;
}

/**
 * A short-cut version of replace() used during bulk load
 * from snapshot.
 */
int
memtx_space_replace_build_next(struct space *space, struct tuple *old_tuple,
			       struct tuple *new_tuple,
			       enum dup_replace_mode mode,
			       struct tuple **result)
{
	struct memtx_engine *memtx = (struct memtx_engine *)space->engine;
	if (memtx->recovery.last_space_id != space->def->id) {
		/* Build PK and possibly SKs of the previous space. */
		if (memtx->recovery.last_space_id != BOX_ID_NIL &&
		    memtx_end_build_snapshot_space(
				memtx, memtx->recovery.last_space_id) != 0)
			return -1;

		/* Use the sort data for secondary keys if required. */
		if (memtx->recovery.sort_data_reader != NULL &&
		    memtx_sort_data_reader_space_init(
				memtx->recovery.sort_data_reader,
				space->def->id) != 0)
			return -1;

		/* Start building the new space's PK. */
		memtx_index_begin_build(space->index[0]);

		memtx->recovery.last_space_id = space->def->id;
	}

	assert(old_tuple == NULL);
	/*
	 * If before_replace trigger changes tuple, the request is updated
	 * and request type is changed to REPLACE, so we can meet
	 * DUP_REPLACE_OR_INSERT here.
	 */
	assert(mode == DUP_INSERT || mode == DUP_REPLACE_OR_INSERT);
	(void)mode;
	*result = NULL;
	if (old_tuple) {
		/*
		 * Called from txn_rollback() In practice
		 * is impossible: all possible checks for tuple
		 * validity are done before the space is changed,
		 * and WAL is off, so this part can't fail.
		 */
		panic("Failed to commit transaction when loading "
		      "from snapshot");
	}

	/* Deal with the MemTX sort data if enabled. */
	if (memtx->recovery.sort_data_reader != NULL &&
	    memtx_sort_data_reader_pk_add_tuple(
			memtx->recovery.sort_data_reader, new_tuple) != 0)
		return -1;

	/* Add the tuple to the PK to be built. */
	if (memtx_index_build_next(space->index[0], new_tuple) != 0)
		return -1;
	memtx_space_update_tuple_stat(space, NULL, new_tuple);
	tuple_ref(new_tuple);
	return 0;
}

/**
 * A short-cut version of replace() used when loading
 * data from XLOG files.
 */
int
memtx_space_replace_primary_key(struct space *space, struct tuple *old_tuple,
				struct tuple *new_tuple,
				enum dup_replace_mode mode,
				struct tuple **result)
{
	size_t region_svp = region_used(&fiber()->gc);
	struct rlist results;
	if (memtx_index_replace(space->index[0], old_tuple, new_tuple, mode,
				&results) != 0)
		return -1;
	struct memtx_index_replace_result *replace_result =
		rlist_first_entry(&results, struct memtx_index_replace_result,
				  link);
	old_tuple = replace_result->replaced.tuple;
	memtx_space_update_tuple_stat(space, old_tuple, new_tuple);
	if (new_tuple != NULL)
		tuple_ref(new_tuple);
	*result = old_tuple;
	memtx_index_replace_results_cleanup(space->index[0], &results);
	region_truncate(&fiber()->gc, region_svp);
	return 0;
}

/**
 * @brief A single method to handle REPLACE, DELETE and UPDATE.
 *
 * @param space space
 * @param old_tuple the tuple that should be removed (can be NULL)
 * @param new_tuple the tuple that should be inserted (can be NULL)
 * @param mode      dup_replace_mode, used only if new_tuple is not
 *                  NULL and old_tuple is NULL, and only for the
 *                  primary key.
 *
 * For DELETE, new_tuple must be NULL. old_tuple must be
 * previously found in the primary key.
 *
 * For REPLACE, old_tuple must be NULL. The additional
 * argument dup_replace_mode further defines how REPLACE
 * should proceed.
 *
 * For UPDATE, both old_tuple and new_tuple must be given,
 * where old_tuple must be previously found in the primary key.
 *
 * Let's consider these three cases in detail:
 *
 * 1. DELETE, old_tuple is not NULL, new_tuple is NULL
 *    The effect is that old_tuple is removed from all
 *    indexes. dup_replace_mode is ignored.
 *
 * 2. REPLACE, old_tuple is NULL, new_tuple is not NULL,
 *    has one simple sub-case and two with further
 *    ramifications:
 *
 *	A. dup_replace_mode is DUP_INSERT. Attempts to insert the
 *	new tuple into all indexes. If *any* of the unique indexes
 *	has a duplicate key, deletion is aborted, all of its
 *	effects are removed, and an error is thrown.
 *
 *	B. dup_replace_mode is DUP_REPLACE. It means an existing
 *	tuple has to be replaced with the new one. To do it, tries
 *	to find a tuple with a duplicate key in the primary index.
 *	If the tuple is not found, throws an error. Otherwise,
 *	replaces the old tuple with a new one in the primary key.
 *	Continues on to secondary keys, but if there is any
 *	secondary key, which has a duplicate tuple, but one which
 *	is different from the duplicate found in the primary key,
 *	aborts, puts everything back, throws an exception.
 *
 *	For example, if there is a space with 3 unique keys and
 *	two tuples { 1, 2, 3 } and { 3, 1, 2 }:
 *
 *	This REPLACE/DUP_REPLACE is OK: { 1, 5, 5 }
 *	This REPLACE/DUP_REPLACE is not OK: { 2, 2, 2 } (there
 *	is no tuple with key '2' in the primary key)
 *	This REPLACE/DUP_REPLACE is not OK: { 1, 1, 1 } (there
 *	is a conflicting tuple in the secondary unique key).
 *
 *	C. dup_replace_mode is DUP_REPLACE_OR_INSERT. If
 *	there is a duplicate tuple in the primary key, behaves the
 *	same way as DUP_REPLACE, otherwise behaves the same way as
 *	DUP_INSERT.
 *
 * 3. UPDATE has to delete the old tuple and insert a new one.
 *    dup_replace_mode is ignored.
 *    Note that old_tuple primary key doesn't have to match
 *    new_tuple primary key, thus a duplicate can be found.
 *    For this reason, and since there can be duplicates in
 *    other indexes, UPDATE is the same as DELETE +
 *    REPLACE/DUP_INSERT.
 *
 * @return old_tuple. DELETE, UPDATE and REPLACE/DUP_REPLACE
 * always produce an old tuple. REPLACE/DUP_INSERT always returns
 * NULL. REPLACE/DUP_REPLACE_OR_INSERT may or may not find
 * a duplicate.
 *
 * The method is all-or-nothing in all cases. Changes are either
 * applied to all indexes, or nothing applied at all.
 *
 * Note, that even in case of REPLACE, dup_replace_mode only
 * affects the primary key, for secondary keys it's always
 * DUP_INSERT.
 *
 * The call never removes more than one tuple: if
 * old_tuple is given, dup_replace_mode is ignored.
 * Otherwise, it's taken into account only for the
 * primary key.
 */
int
memtx_space_replace_all_keys(struct space *space, struct tuple *old_tuple,
			     struct tuple *new_tuple,
			     enum dup_replace_mode mode,
			     struct tuple **result)
{
	return memtx_tx_add_stmt(space, old_tuple, new_tuple, mode, result);
}

static inline enum dup_replace_mode
dup_replace_mode(uint16_t op)
{
	return op == IPROTO_INSERT ? DUP_INSERT : DUP_REPLACE_OR_INSERT;
}

/**
 * Prepare tuple for insertion into index as user-visible tuple and stored
 * tuple may differ in format.
 */
static struct tuple *
memtx_space_prepare_index_tuple(struct tuple_format *format,
				struct tuple *tuple)
{
	if (format->is_compressed)
		return memtx_tuple_compress(tuple);
	else
		return tuple;
}

/**
 * Prepare the MemTX statement rollback info: set tuples and savepoint.
 * Steals the tuple references.
 */
static void
memtx_set_replace_rollback_info(struct txn_stmt *stmt,
				struct tuple *old_index_tuple,
				struct tuple *new_index_tuple,
				struct region *region)
{
	struct memtx_stmt_rollback_info *undo =
		memtx_stmt_rollback_info_new(region);
	if (old_index_tuple != NULL)
		memtx_stmt_rollback_info_add_old_tuple(undo, old_index_tuple,
						       region);
	if (new_index_tuple != NULL)
		memtx_stmt_rollback_info_set_new_tuple(undo, new_index_tuple);
	stmt->engine_savepoint = undo;
}

/**
 * Take actions required after replace in space is finished:
 * - set transactional information
 * - track new tuple in space upgrade
 */
static void
memtx_space_complete_replace(struct space *space, struct txn *txn,
			     struct tuple *old_index_tuple,
			     struct tuple *new_index_tuple)
{
	if (space->upgrade != NULL && new_index_tuple != NULL)
		memtx_space_upgrade_track_tuple(space->upgrade,
						new_index_tuple);
	struct txn_stmt *stmt = txn_current_stmt(txn);
	struct region *region = tx_region_acquire(txn);
	memtx_set_replace_rollback_info(stmt, old_index_tuple,
					new_index_tuple, region);
	tx_region_release(txn, TX_ALLOC_SYSTEM);
}

static int
memtx_space_execute_replace(struct space *space, struct txn *txn,
			    struct request *request, struct tuple **result)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct txn_stmt *stmt = txn_current_stmt(txn);
	struct tuple *new_tuple =
		space->format->vtab.tuple_new(space->format, request->tuple,
					      request->tuple_end);
	if (new_tuple == NULL) {
		error_set_space(diag_last_error(diag_get()), space->def);
		return -1;
	}
	stmt->new_tuple = new_tuple;
	tuple_ref(new_tuple);
	struct tuple *new_index_tuple = memtx_space_prepare_index_tuple(
						space->format, new_tuple);
	if (new_index_tuple == NULL)
		return -1;
	tuple_ref(new_index_tuple);
	struct tuple *old_index_tuple;
	if (memtx_space->replace(space, NULL, new_index_tuple,
				 dup_replace_mode(request->type),
				 &old_index_tuple) != 0) {
		tuple_unref(new_index_tuple);
		return -1;
	}
	memtx_space_complete_replace(space, txn, old_index_tuple,
				     new_index_tuple);
	if (old_index_tuple != NULL) {
		struct tuple *old_tuple = old_index_tuple;
		if (memtx_prepare_result_tuple(space, &old_tuple) != 0)
			return -1;
		stmt->old_tuple = old_tuple;
		tuple_ref(old_tuple);
	}
	*result = new_tuple;
	return 0;
}

static int
memtx_space_execute_delete(struct space *space, struct txn *txn,
			   struct request *request, struct tuple **result)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct txn_stmt *stmt = txn_current_stmt(txn);
	/* Try to find the tuple by unique key. */
	struct index *pk = index_find(space, request->index_id);
	if (pk == NULL)
		return -1;
	const char *key = request->key;
	uint32_t part_count = mp_decode_array(&key);
	if (exact_key_validate(pk->def, key, part_count) != 0)
		return -1;
	struct tuple *old_index_tuple;
	if (memtx_index_get_internal(pk, key, part_count,
				     &old_index_tuple, /*is_rw=*/true) != 0)
		return -1;
	if (old_index_tuple == NULL) {
		*result = NULL;
		return 0;
	}

	struct tuple *old_tuple = old_index_tuple;
	if (memtx_prepare_result_tuple(space, &old_tuple) != 0)
		return -1;
	stmt->old_tuple = old_tuple;
	tuple_ref(old_tuple);
	struct tuple *deleted;
	if (memtx_space->replace(space, old_index_tuple, NULL,
				 DUP_REPLACE_OR_INSERT, &deleted) != 0)
		return -1;
	assert(deleted == old_index_tuple);
	memtx_space_complete_replace(space, txn, old_index_tuple, NULL);
	*result = old_tuple;
	return 0;
}

static int
memtx_space_execute_update(struct space *space, struct txn *txn,
			   struct request *request, struct tuple **result)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct txn_stmt *stmt = txn_current_stmt(txn);
	/* Try to find the tuple by unique key. */
	struct index *pk = index_find(space, request->index_id);
	if (pk == NULL)
		return -1;
	const char *key = request->key;
	uint32_t part_count = mp_decode_array(&key);
	if (exact_key_validate(pk->def, key, part_count) != 0)
		return -1;
	struct tuple *old_index_tuple;
	if (memtx_index_get_internal(pk, key, part_count,
				     &old_index_tuple, /*is_rw=*/true) != 0)
		return -1;

	if (old_index_tuple == NULL) {
		*result = NULL;
		return 0;
	}
	struct tuple *old_tuple = old_index_tuple;
	if (memtx_prepare_result_tuple(space, &old_tuple) != 0)
		return -1;
	stmt->old_tuple = old_tuple;
	tuple_ref(old_tuple);

	/* Update the tuple; legacy, request ops are in request->tuple */
	uint32_t new_size = 0, bsize;
	struct tuple_format *format = space->format;
	const char *old_data = tuple_data_range(old_tuple, &bsize);
	size_t region_svp = region_used(&fiber()->gc);
	const char *new_data =
		xrow_update_execute(request->tuple, request->tuple_end,
				    old_data, old_data + bsize, format,
				    &new_size, request->index_base, NULL);
	if (new_data == NULL) {
		error_set_index(diag_last_error(diag_get()), pk->def);
		return -1;
	}

	struct tuple *new_tuple =
		space->format->vtab.tuple_new(format, new_data,
					      new_data + new_size);
	region_truncate(&fiber()->gc, region_svp);
	if (new_tuple == NULL) {
		error_set_index(diag_last_error(diag_get()), pk->def);
		return -1;
	}
	stmt->new_tuple = new_tuple;
	tuple_ref(new_tuple);
	struct tuple *new_index_tuple = memtx_space_prepare_index_tuple(
						format, new_tuple);
	if (new_index_tuple == NULL)
		return -1;
	tuple_ref(new_index_tuple);
	struct tuple *deleted;
	if (memtx_space->replace(space, old_index_tuple, new_index_tuple,
				 DUP_REPLACE, &deleted) != 0) {
		tuple_unref(new_index_tuple);
		return -1;
	}
	assert(deleted == old_index_tuple);
	memtx_space_complete_replace(space, txn, old_index_tuple,
				     new_index_tuple);
	*result = new_tuple;
	return 0;
}

static int
memtx_space_execute_upsert(struct space *space, struct txn *txn,
			   struct request *request)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct txn_stmt *stmt = txn_current_stmt(txn);
	/*
	 * Check all tuple fields: we should produce an error on
	 * malformed tuple even if upsert turns into an update.
	 */
	if (tuple_validate_raw(space->format, request->tuple)) {
		error_set_space(diag_last_error(diag_get()), space->def);
		return -1;
	}

	struct index *index = index_find(space, 0);
	if (index == NULL)
		return -1;

	uint32_t part_count = index->def->key_def->part_count;
	size_t region_svp = region_used(&fiber()->gc);
	/* Extract the primary key from tuple. */
	const char *key = tuple_extract_key_raw(request->tuple,
						request->tuple_end,
						index->def->key_def,
						MULTIKEY_NONE, NULL);
	if (key == NULL)
		return -1;
	/* Cut array header */
	mp_decode_array(&key);

	/* Try to find the tuple by primary key. */
	struct tuple *old_index_tuple;
	int rc = memtx_index_get_internal(index, key, part_count,
					  &old_index_tuple, /*is_rw=*/true);
	region_truncate(&fiber()->gc, region_svp);
	if (rc != 0)
		return -1;

	struct tuple_format *format = space->format;
	struct tuple *new_tuple = NULL;
	if (old_index_tuple == NULL) {
		/**
		 * Old tuple was not found. A write optimized
		 * engine may only know this after commit, so
		 * some errors which happen on this branch would
		 * only make it to the error log in it.
		 * To provide identical semantics, we should not throw
		 * anything. However, considering the kind of
		 * error which may occur, throwing it won't break
		 * cross-engine compatibility:
		 * - update ops are checked before commit
		 * - OOM may happen at any time
		 * - duplicate key has to be checked by
		 *   write-optimized engine before commit, so if
		 *   we get it here, it's also OK to throw it
		 * @sa https://github.com/tarantool/tarantool/issues/1156
		 */
		if (xrow_update_check_ops(request->ops, request->ops_end,
					  format, request->index_base) != 0) {
			error_set_space(diag_last_error(diag_get()),
					space->def);
			return -1;
		}
		new_tuple =
			space->format->vtab.tuple_new(format, request->tuple,
						      request->tuple_end);
		if (new_tuple == NULL)
			return -1;
		stmt->new_tuple = new_tuple;
		tuple_ref(new_tuple);
	} else {
		struct tuple *old_tuple = old_index_tuple;
		if (memtx_prepare_result_tuple(space, &old_tuple) != 0)
			return -1;
		stmt->old_tuple = old_tuple;
		tuple_ref(old_tuple);
		uint32_t new_size = 0, bsize;
		const char *old_data = tuple_data_range(old_tuple, &bsize);
		/*
		 * Update the tuple.
		 * xrow_upsert_execute() fails on totally wrong
		 * tuple ops, but ignores ops that not suitable
		 * for the tuple.
		 */
		uint64_t column_mask = COLUMN_MASK_FULL;
		size_t region_svp = region_used(&fiber()->gc);
		const char *new_data =
			xrow_upsert_execute(request->ops, request->ops_end,
					    old_data, old_data + bsize,
					    format, &new_size,
					    request->index_base, false,
					    &column_mask);
		if (new_data == NULL) {
			error_set_space(diag_last_error(diag_get()),
					space->def);
			return -1;
		}

		new_tuple =
			space->format->vtab.tuple_new(format, new_data,
						      new_data + new_size);
		region_truncate(&fiber()->gc, region_svp);
		if (new_tuple == NULL) {
			error_set_space(diag_last_error(diag_get()),
					space->def);
			return -1;
		}
		stmt->new_tuple = new_tuple;
		tuple_ref(new_tuple);

		struct index *pk = space->index[0];
		if (!key_update_can_be_skipped(pk->def->key_def->column_mask,
					       column_mask) &&
		    tuple_compare(old_tuple, HINT_NONE, new_tuple,
				  HINT_NONE, pk->def->key_def) != 0) {
			/* Primary key is changed: log error and do nothing. */
			diag_set(ClientError, ER_CANT_UPDATE_PRIMARY_KEY,
				 space_name(space), space_id(space),
				 old_tuple, new_tuple, NULL);
			diag_log();
			tuple_unref(old_tuple);
			stmt->old_tuple = NULL;
			tuple_unref(new_tuple);
			stmt->new_tuple = NULL;
			return 0;
		}
	}
	rc = -1;
	assert(new_tuple != NULL);
	struct tuple *new_index_tuple = memtx_space_prepare_index_tuple(
						format, new_tuple);
	if (new_index_tuple == NULL)
		return -1;
	tuple_ref(new_index_tuple);
	/*
	 * It's OK to use DUP_REPLACE_OR_INSERT: we don't risk
	 * inserting a new tuple if the old one exists, since
	 * we checked this case explicitly and skipped the upsert
	 * above.
	 */
	struct tuple *deleted;
	if (memtx_space->replace(space, old_index_tuple, new_index_tuple,
				 DUP_REPLACE_OR_INSERT, &deleted) != 0) {
		tuple_unref(new_index_tuple);
		return -1;
	}
	assert(old_index_tuple == deleted);
	memtx_space_complete_replace(space, txn, old_index_tuple,
				     new_index_tuple);
	/* Return nothing: UPSERT does not return data. */
	return 0;
}

/**
 * Implementation of range delete.
 */
static int
memtx_space_execute_delete_range(struct space *space, struct txn *txn,
				 struct request *request)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	/*
	 * It might so happen that during WAL recovery secondary indexes of the
	 * space are not yet built (it's been deyaled up until the recovery has
	 * finished). So we won't be able to use SKs for delete. It might change
	 * in the future but let's only support range delete through primary key
	 * for now.
	 */
	if (request->index_id != 0) {
		diag_set(ClientError, ER_UNSUPPORTED, "Engine 'memtx'",
			 "delete_range() on secondary index");
		return -1;
	}
	struct index *pk = index_find(space, request->index_id);
	if (pk == NULL)
		return -1;
	const char *begin_key = request->begin_key;
	const char *end_key = request->end_key;
	uint32_t begin_key_part_count = mp_decode_array(&begin_key);
	uint32_t end_key_part_count = mp_decode_array(&end_key);
	if (delete_range_validate(pk->def, begin_key, begin_key_part_count,
				  end_key, end_key_part_count) != 0)
		return -1;

	/* Find and delete the tuples. */
	int rc = -1;
	struct iterator *it = index_create_iterator(pk, ITER_GE, begin_key,
						    begin_key_part_count);
	if (it == NULL)
		return -1;
	struct region *region = tx_region_acquire(txn);
	struct memtx_stmt_rollback_info *undo =
		memtx_stmt_rollback_info_new(region);
	while (true) {
		struct tuple *old_index_tuple;
		if (iterator_next_internal(it, &old_index_tuple) != 0)
			goto end;

		/* Up to the end if end key part count is 0. */
		if (old_index_tuple == NULL ||
		    (end_key_part_count != 0 &&
		     tuple_compare_with_key(old_index_tuple, HINT_NONE, end_key,
					    end_key_part_count, HINT_NONE,
					    pk->def->key_def) >= 0))
			break;

		/* Delete the tuple. */
		struct tuple *deleted;
		if (memtx_space->replace(space, old_index_tuple, NULL,
					 DUP_REPLACE_OR_INSERT,
					 &deleted) != 0)
			goto end;
		assert(deleted == old_index_tuple);
		memtx_stmt_rollback_info_add_old_tuple(undo, old_index_tuple,
						       region);
	}
	iterator_delete(it);
	rc = 0;

end:
	/* Set the rollback info. */
	tx_region_release(txn, TX_ALLOC_SYSTEM);
	struct txn_stmt *stmt = txn_current_stmt(txn);
	if (undo->old_tuples != NULL)
		stmt->engine_savepoint = undo;
	return rc;
}

/**
 * This function simply creates new memtx tuple, refs it and calls space's
 * replace function. In constrast to original memtx_space_execute_replace(), it
 * doesn't handle any transaction routine.
 * Ephemeral spaces shouldn't be involved in transaction routine, since
 * they are used only for internal purposes. Moreover, ephemeral spaces
 * can be created and destroyed within one transaction and rollback of already
 * destroyed space may lead to undefined behaviour. For this reason it
 * doesn't take txn as an argument.
 */
static int
memtx_space_ephemeral_replace(struct space *space, const char *tuple,
				      const char *tuple_end)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct tuple *new_tuple =
		space->format->vtab.tuple_new(space->format, tuple, tuple_end);
	if (new_tuple == NULL)
		return -1;
	struct tuple *old_tuple;
	if (memtx_space->replace(space, NULL, new_tuple,
				 DUP_REPLACE_OR_INSERT, &old_tuple) != 0) {
		space->format->vtab.tuple_delete(space->format, new_tuple);
		return -1;
	}
	if (old_tuple != NULL)
		tuple_unref(old_tuple);
	return 0;
}

/**
 * Delete tuple with given key from primary index. Tuple checking is omitted
 * due to the ability of ephemeral spaces to hold nulls in primary key.
 * Generally speaking, it is not correct behaviour owing to ambiguity when
 * fetching/deleting tuple from space with several tuples containing
 * nulls in PK. On the other hand, ephemeral spaces are used only for internal
 * needs, so if it is guaranteed that no such situation occur
 * (when several tuples with nulls in PK exist), it is OK to allow
 * insertion nulls in PK.
 *
 * Similarly to ephemeral replace function,
 * it isn't involved in any transaction routine.
 */
static int
memtx_space_ephemeral_delete(struct space *space, const char *key)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct index *primary_index = space_index(space, 0 /* primary index*/);
	if (primary_index == NULL)
		return -1;
	uint32_t part_count = mp_decode_array(&key);
	struct tuple *old_tuple;
	if (index_get(primary_index, key, part_count, &old_tuple) != 0)
		return -1;
	if (old_tuple != NULL) {
		if (memtx_space->replace(space, old_tuple, NULL,
					 DUP_REPLACE, &old_tuple) != 0)
			return -1;
		tuple_unref(old_tuple);
	}
	return 0;
}

static int
memtx_space_ephemeral_rowid_next(struct space *space, uint64_t *rowid)
{
	assert(rowid != NULL);
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	*rowid = memtx_space->rowid++;
	return 0;
}

int
memtx_space_recover_snapshot_row(struct space *space, struct request *request)
{
	assert(request->type == IPROTO_INSERT);
	int rc = -1;
	struct tuple *new_tuple =
		space->format->vtab.tuple_new(space->format, request->tuple,
					      request->tuple_end);
	if (new_tuple == NULL) {
		error_set_space(diag_last_error(diag_get()), space->def);
		return -1;
	}
	tuple_ref(new_tuple);
	struct tuple *new_index_tuple = memtx_space_prepare_index_tuple(
						space->format, new_tuple);
	if (new_index_tuple == NULL)
		goto out;
	tuple_ref(new_index_tuple);
	struct tuple *old_index_tuple;
	if (memtx_space_replace_build_next(space, /*old_tuple=*/NULL,
					   new_index_tuple, DUP_INSERT,
					   &old_index_tuple) != 0)
		goto out;
	assert(old_index_tuple == NULL);
	if (space->upgrade != NULL)
		memtx_space_upgrade_track_tuple(space->upgrade,
						new_index_tuple);
	rc = 0;
out:
	tuple_unref(new_tuple);
	if (new_index_tuple != NULL)
		tuple_unref(new_index_tuple);
	return rc;
}

/* }}} DML */

/* {{{ DDL */

static int
memtx_space_check_index_def(struct space *space, struct index_def *index_def)
{
	struct key_def *key_def = index_def->key_def;
	const struct index_opts *opts = &index_def->opts;

	if (key_def->is_nullable) {
		if (index_def->iid == 0) {
			diag_set(ClientError, ER_NULLABLE_PRIMARY,
				 space_name(space));
			return -1;
		}
		if (index_def->type != TREE) {
			diag_set(ClientError, ER_UNSUPPORTED,
				 index_type_strs[index_def->type],
				 "nullable parts");
			return -1;
		}
	}
	switch (index_def->type) {
	case HASH:
		if (! index_def->opts.is_unique) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "HASH index must be unique");
			return -1;
		}
		if (key_def->is_multikey) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "HASH index cannot be multikey");
			return -1;
		}
		if (key_def->for_func_index) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "HASH index can not use a function");
			return -1;
		}
		break;
	case TREE:
		/* TREE index has no limitations. */
		break;
	case VECTOR:
		if (index_def->iid == 0) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "VECTOR must be a secondary index");
			return -1;
		}
		if (opts->vector_m < 4 || opts->vector_m > 64 ||
		    opts->vector_ef_construction < opts->vector_m ||
		    opts->vector_ef_construction > 8192 ||
		    opts->vector_ef_search < 1 ||
		    opts->vector_ef_search > 8192) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "HNSW options are outside server bounds");
			return -1;
		}
		if (key_def->part_count != 1) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "Vector index key can not be multipart");
			return -1;
		}
		if (opts->is_unique) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "Vector index can not be unique");
			return -1;
		}
		if (key_def->parts[0].type != FIELD_TYPE_EMBEDDING) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "Vector index field type must be EMBEDDING");
			return -1;
		}
		if (key_def->is_multikey) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "Vector index cannot be multikey");
			return -1;
		}
		if (key_def->for_func_index) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "Vector index can not use a function");
			return -1;
		}
		if (opts->dimension < 1 ||
		    opts->dimension > MEMTX_VECTOR_MAX_DIMENSION) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 tt_sprintf("Vector index dimension must be "
					    "between 1 and %d",
					    MEMTX_VECTOR_MAX_DIMENSION));
			return -1;
		}
		break;
	case RTREE:
		if (key_def->part_count != 1) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "RTREE index key can not be multipart");
			return -1;
		}
		if (index_def->opts.is_unique) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "RTREE index can not be unique");
			return -1;
		}
		if (key_def->parts[0].type != FIELD_TYPE_ARRAY) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "RTREE index field type must be ARRAY");
			return -1;
		}
		if (key_def->is_multikey) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "RTREE index cannot be multikey");
			return -1;
		}
		if (key_def->for_func_index) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "RTREE index can not use a function");
			return -1;
		}
		/* no furter checks of parts needed */
		return 0;
	case BITSET:
		if (key_def->part_count != 1) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "BITSET index key can not be multipart");
			return -1;
		}
		if (index_def->opts.is_unique) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "BITSET can not be unique");
			return -1;
		}
		if (key_def->parts[0].type != FIELD_TYPE_UNSIGNED &&
		    key_def->parts[0].type != FIELD_TYPE_STRING &&
		    key_def->parts[0].type != FIELD_TYPE_VARBINARY) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "BITSET index field type must be "
	 			 "NUM or STR or VARBINARY");
			return -1;
		}
		if (key_def->is_multikey) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "BITSET index cannot be multikey");
			return -1;
		}
		if (key_def->for_func_index) {
			diag_set(ClientError, ER_MODIFY_INDEX,
				 index_def->name, space_name(space),
				 "BITSET index can not use a function");
			return -1;
		}
		/* no furter checks of parts needed */
		return 0;
	default:
		diag_set(ClientError, ER_INDEX_TYPE,
			 index_def->name, space_name(space));
		return -1;
	}

	if (index_def->type != TREE && index_def->opts.hint == INDEX_HINT_ON &&
	    recovery_state == FINISHED_RECOVERY) {
		/*
		 * The error is silenced during recovery to be able to recover
		 * the indexes with incorrect hint options.
		 */
		diag_set(ClientError, ER_MODIFY_INDEX, index_def->name,
			 space_name(space),
			 "hint is only reasonable with memtx tree index");
		return -1;
	}

	/* Only HASH and TREE indexes check parts there. */
	if (index_def->type != VECTOR &&
	    index_def_check_field_types(index_def, space_name(space)) != 0)
		return -1;
	if (index_def->opts.covered_field_count != 0) {
		diag_set(ClientError, ER_UNSUPPORTED, "memtx",
			 "covering index");
		return -1;
	}
	if (index_def->opts.aggregates != NULL) {
		diag_set(ClientError, ER_UNSUPPORTED, "memtx",
			 "'aggregates' option");
		return -1;
	}
	return 0;
}

static struct index *
sequence_data_index_new(struct memtx_engine *memtx, struct index_def *def)
{
	struct index *index = memtx_hash_index_new(memtx, def);
	if (index == NULL)
		return NULL;

	static struct memtx_index_vtab vtab;
	static bool vtab_initialized;
	if (!vtab_initialized) {
		vtab = *(struct memtx_index_vtab *)index->vtab;
		vtab.base.create_read_view = sequence_data_read_view_create;
		vtab_initialized = true;
	}

	index->vtab = (struct index_vtab *)&vtab;
	return index;
}

static struct index *
memtx_space_create_index(struct space *space, struct index_def *index_def)
{
	struct memtx_engine *memtx = (struct memtx_engine *)space->engine;

	if (space->def->id == BOX_SEQUENCE_DATA_ID) {
		/*
		 * The content of _sequence_data is not updated
		 * when a sequence is used for auto increment in
		 * a space. To make sure all sequence values are
		 * written to snapshot, use a special snapshot
		 * iterator that walks over the sequence cache.
		 */
		return sequence_data_index_new(memtx, index_def);
	}

	switch (index_def->type) {
	case HASH:
		return memtx_hash_index_new(memtx, index_def);
	case TREE:
		return memtx_tree_index_new(memtx, index_def);
	case RTREE:
		return memtx_rtree_index_new(memtx, index_def);
	case VECTOR:
		return memtx_vector_index_new(memtx, index_def);
	case BITSET:
		return memtx_bitset_index_new(memtx, index_def);
	default:
		unreachable();
		return NULL;
	}
}

/**
 * Replicate engine state in a newly created space.
 * This function is invoked when executing a replace into _index
 * space originating either from a snapshot or from the binary
 * log. It brings the newly created space up to date with the
 * engine recovery state: if the event comes from the snapshot,
 * then the primary key is not built, otherwise it's created
 * right away.
 */
static int
memtx_space_add_primary_key(struct space *space)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	struct memtx_engine *memtx = (struct memtx_engine *)space->engine;
	switch (memtx->state) {
	case MEMTX_INITIALIZED:
		panic("can't create a new space before snapshot recovery");
		break;
	case MEMTX_INITIAL_RECOVERY:
		memtx_space->replace = memtx_space_replace_build_next;
		break;
	case MEMTX_FINAL_RECOVERY:
		memtx_space->replace = memtx_space_replace_primary_key;
		break;
	case MEMTX_OK:
		memtx_space->replace = memtx_space_replace_all_keys;
		break;
	}
	return 0;
}

/*
 * Ongoing index build or format check state used by
 * corrseponding on_replace triggers.
 */
struct memtx_ddl_state {
	/* The index being built. */
	struct index *index;
	/* New format to be enforced. */
	struct tuple_format *format;
	/* Operation cursor. Marks the last processed tuple to date */
	struct tuple *cursor;
	/* Primary key key_def to compare new tuples with cursor. */
	struct key_def *cmp_def;
	/*
	 * List of all transactional triggers created by the DDL for concurrent
	 * statements. They must be destroyed when the DDL is over since the
	 * object is going to be invalidated. It is OK because all owners of
	 * the triggers are already prepared and on their rollback the DDL
	 * will be rolled back as well and on their commit we won't need the
	 * triggers anymore.
	 *
	 * NB: must be used only without MVCC, otherwise something must have
	 * gone wrong.
	 */
	struct rlist stmt_triggers;
	struct diag diag;
	int rc;
};

static int
memtx_check_on_replace(struct trigger *trigger, void *event)
{
	struct memtx_ddl_state *state = trigger->data;
	struct txn_stmt *stmt = (struct txn_stmt *)event;

	/* Nothing to check on DELETE. */
	if (stmt->new_tuple == NULL)
		return 0;

	/* We have already failed. */
	if (state->rc != 0)
		return 0;

	/*
	 * Only check format for already processed part of the space,
	 * all the tuples inserted below cursor will be checked by the
	 * main routine later.
	 */
	if (tuple_compare(state->cursor, HINT_NONE, stmt->new_tuple, HINT_NONE,
			  state->cmp_def) < 0)
		return 0;

	state->rc = memtx_tuple_validate(state->format, stmt->new_tuple);
	if (state->rc != 0)
		diag_move(diag_get(), &state->diag);
	return 0;
}

static int
memtx_space_check_format(struct space *space, struct tuple_format *format)
{
	struct txn *txn = in_txn();

	if (tuple_format1_can_store_format2_tuples(format, space->format))
		return 0;
	if (space->index_count == 0)
		return 0;
	struct index *pk = space->index[0];
	if (index_size(pk) == 0)
		return 0;

	if (txn_check_singlestatement(txn, "space format check") != 0)
		return -1;

	struct iterator *it = index_create_iterator(pk, ITER_ALL, NULL, 0);
	if (it == NULL)
		return -1;

	struct memtx_engine *memtx = (struct memtx_engine *)space->engine;
	struct memtx_ddl_state state;
	state.format = format;
	state.cmp_def = pk->def->key_def;
	state.rc = 0;
	diag_create(&state.diag);
	rlist_create(&state.stmt_triggers);

	struct trigger on_replace;
	trigger_create(&on_replace, memtx_check_on_replace, &state, NULL);
	trigger_add(&space->on_replace, &on_replace);

	int rc;
	struct tuple *tuple;
	size_t count = 0;
	while ((rc = iterator_next_internal(it, &tuple)) == 0 &&
	       tuple != NULL) {
		/*
		 * Check that the tuple is OK according to the
		 * new format.
		 */
		rc = memtx_tuple_validate(format, tuple);
		if (rc != 0)
			break;

		state.cursor = tuple;
		tuple_ref(state.cursor);

		if (++count % MEMTX_DDL_YIELD_LOOPS == 0 &&
		    memtx->state == MEMTX_OK)
			fiber_sleep(0);

		ERROR_INJECT_YIELD(ERRINJ_CHECK_FORMAT_DELAY);

		ERROR_INJECT_COUNTDOWN(ERRINJ_CHECK_FORMAT_DELAY_COUNTDOWN, {
			struct errinj *e =
				errinj(ERRINJ_CHECK_FORMAT_DELAY, ERRINJ_BOOL);
			e->bparam = true;
			ERROR_INJECT_YIELD(ERRINJ_CHECK_FORMAT_DELAY);
		});

		tuple_unref(state.cursor);
		if (state.rc != 0) {
			rc = -1;
			diag_move(&state.diag, diag_get());
			break;
		}
	}
	iterator_delete(it);
	diag_destroy(&state.diag);
	trigger_clear(&on_replace);
	assert(rlist_empty(&state.stmt_triggers));
	return rc;
}

static void
memtx_space_drop_primary_key(struct space *space)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	/*
	 * Reset 'replace' callback so that:
	 * - DML returns proper errors rather than crashes the
	 *   program.
	 * - When a new primary key is finally added, the space
	 *   can be put back online properly.
	 */
	memtx_space->replace = memtx_space_replace_no_keys;
}

static void
memtx_init_system_space(struct space *space)
{
	struct memtx_space *memtx_space = (struct memtx_space *)space;
	memtx_space->replace = memtx_space_replace_all_keys;
}

static void
memtx_init_ephemeral_space(struct space *space)
{
	memtx_space_add_primary_key(space);
}

/*
 * Struct to allocate by memtx_build_on_replace trigger, contains
 * transactional statement triggers with their data.
 */
struct memtx_build_stmt_trigger {
	/** Link in memtx_ddl_state::stmt_triggers. */
	struct rlist in_state;
	/** See memtx_build_on_replace_rollback. */
	struct trigger on_rollback;
	/** See memtx_build_on_replace_commit. */
	struct trigger on_commit;
	/** State of the DDL. */
	struct memtx_ddl_state *state;
};

/**
 * Rolls back a replace in the index that was done during its
 * background build.
 */
static int
memtx_build_on_replace_rollback(struct trigger *base, void *event)
{
	struct txn_stmt *stmt = (struct txn_stmt *)event;
	struct memtx_build_stmt_trigger *trigger =
		container_of(base, struct memtx_build_stmt_trigger,
			     on_rollback);
	struct memtx_ddl_state *state = trigger->state;

	/* The trigger is fired and will be deleted - remove from the state. */
	rlist_del_entry(trigger, in_state);
	assert(stmt != NULL);
	bool is_vector = state->index->def->type == VECTOR;
	if (is_vector && state->rc != 0)
		return 0;

	struct memtx_stmt_rollback_info *undo =
		(typeof(undo))stmt->engine_savepoint;
	struct tuple *old_tuple;
	memtx_tuple_list_foreach_or_null(undo->old_tuples, old_tuple, {
		struct tuple *cmp_tuple = undo->new_tuple != NULL ?
					  undo->new_tuple : old_tuple;
		/*
		 * Only rollback the already built part of an index. In case of
		 * a range delete, this can be more tuples than deleted in the
		 * `memtx_build_on_replace` if the build cursor has advanced
		 * after the range delete and before this rollback, so we check
		 * all deleted tuples again.
		 */
		if (tuple_compare(state->cursor, HINT_NONE, cmp_tuple,
				  HINT_NONE, state->cmp_def) < 0)
			continue;
		/*
		 * The VECTOR cursor may have passed a row that was deleted
		 * before the build checked it against the new format.
		 */
		if (is_vector && old_tuple != NULL &&
		    memtx_tuple_validate(state->format, old_tuple) != 0) {
			state->rc = -1;
			diag_move(diag_get(), &state->diag);
			return 0;
		}
		assert(is_vector || old_tuple == NULL ||
		       memtx_tuple_validate(state->format, old_tuple) == 0);
		/*
		 * Use DUP_REPLACE_OR_INSERT mode because if we tried to
		 * replace a tuple with a duplicate at a unique index,
		 * this trigger would not be called.
		 */
		state->rc = memtx_index_replace(state->index,
						undo->new_tuple, old_tuple,
						DUP_REPLACE_OR_INSERT, NULL);
		if (state->rc != 0) {
			diag_move(diag_get(), &state->diag);
			return 0;
		}
	});
	/*
	 * All tuples stored in a memtx space are
	 * referenced by the primary index. That is
	 * why we need to ref new tuple and unref old tuple.
	 */
	if (state->index->def->iid == 0) {
		memtx_tuple_list_foreach(undo->old_tuples, old_tuple, {
			tuple_ref(old_tuple);
		});
		if (undo->new_tuple != NULL)
			tuple_unref(undo->new_tuple);
	}

	return 0;
}

/**
 * Deletes the transactional statement triggers from
 * memtx_ddl_state::stmt_triggers since they are going to be deleted.
 */
static int
memtx_build_on_replace_commit(struct trigger *base, void *event)
{
	(void)event;
	struct memtx_build_stmt_trigger *trigger =
		container_of(base, struct memtx_build_stmt_trigger, on_commit);
	rlist_del_entry(trigger, in_state);
	return 0;
}

static int
memtx_build_on_replace(struct trigger *trigger, void *event)
{
	struct memtx_ddl_state *state = trigger->data;
	struct txn_stmt *stmt = (struct txn_stmt *)event;

	bool is_vector = state->index->def->type == VECTOR;
	if (is_vector && state->rc != 0)
		return 0;

	struct memtx_stmt_rollback_info *undo =
		(typeof(undo))stmt->engine_savepoint;
	struct tuple *old_tuple;
	bool replaced_in_built_range = false;
	memtx_tuple_list_foreach_or_null(undo->old_tuples, old_tuple, {
		struct tuple *cmp_tuple = undo->new_tuple != NULL ?
					  undo->new_tuple : old_tuple;
		/*
		 * Only update the already built part of an index. All the
		 * other tuples will be inserted when build continues.
		 */
		if (tuple_compare(state->cursor, HINT_NONE, cmp_tuple,
				  HINT_NONE, state->cmp_def) < 0)
			continue;

		replaced_in_built_range = true;
		if (undo->new_tuple != NULL &&
		    memtx_tuple_validate(state->format, undo->new_tuple) != 0) {
			state->rc = -1;
			diag_move(diag_get(), &state->diag);
			return 0;
		}

		enum dup_replace_mode mode = state->index->def->opts.is_unique ?
					     DUP_INSERT : DUP_REPLACE_OR_INSERT;
		state->rc = memtx_index_replace(state->index, old_tuple,
						undo->new_tuple, mode, NULL);
		if (state->rc != 0) {
			diag_move(diag_get(), &state->diag);
			return 0;
		}
	});
	/*
	 * A prepared writer can roll back after the VECTOR cursor has passed
	 * a key that was still ahead of it when the statement ran.
	 */
	if (!replaced_in_built_range && !is_vector)
		return 0;
	/*
	 * All tuples stored in a memtx space are
	 * referenced by the primary index. That is
	 * why we need to ref new tuple and unref old tuple.
	 */
	if (state->index->def->iid == 0) {
		if (undo->new_tuple != NULL)
			tuple_ref(undo->new_tuple);
		memtx_tuple_list_foreach(undo->old_tuples, old_tuple, {
			tuple_unref(old_tuple);
		});
	}
	/*
	 * Set on_rollback trigger on stmt to avoid
	 * problem when rollbacked changes appears in
	 * built-in-background index.
	 */
	struct memtx_build_stmt_trigger *stmt_trigger =
		xregion_alloc_object(&in_txn()->region,
				     struct memtx_build_stmt_trigger);
	rlist_add_entry(&state->stmt_triggers, stmt_trigger, in_state);
	stmt_trigger->state = state;

	trigger_create(&stmt_trigger->on_rollback,
		       memtx_build_on_replace_rollback, NULL, NULL);
	trigger_create(&stmt_trigger->on_commit,
		       memtx_build_on_replace_commit, NULL, NULL);
	txn_stmt_on_rollback(stmt, &stmt_trigger->on_rollback);
	txn_stmt_on_commit(stmt, &stmt_trigger->on_commit);
	return 0;
}

/**
 * DDL on a fully temporary space can commit while a writer that also
 * changed a persistent space is waiting for WAL. The writer still needs
 * the old space to finish its statements, even a no-op DELETE.
 */
static int
memtx_space_check_vector_build(struct space *space, struct index *index)
{
	if (index->def->type != VECTOR || !space_is_temporary(space))
		return 0;
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns) {
		if (txn == in_txn() || txn_has_flag(txn, TXN_IS_DONE))
			continue;
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &txn->stmts, next) {
			if (stmt->space == space) {
				diag_set(ClientError, ER_TRANSACTION_CONFLICT);
				return -1;
			}
		}
	}
	return 0;
}

/** Rollback trigger for a writer prepared before the VECTOR build. */
struct memtx_build_writer {
	/** Installed until either the writer or the build finishes. */
	struct trigger on_rollback;
	/** Next trigger allocated by the build transaction. */
	struct memtx_build_writer *next;
};

static int
memtx_build_on_writer_rollback(struct trigger *trigger, void *event)
{
	(void)event;
	bool *rolled_back = trigger->data;
	*rolled_back = true;
	return 0;
}

/**
 * These writes preceded the build's on_replace trigger. A rollback could
 * therefore restore a tuple behind the cursor without updating the new index.
 */
static struct memtx_build_writer *
memtx_build_watch_writers(struct space *space, bool *rolled_back)
{
	struct memtx_build_writer *writers = NULL;
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns) {
		if (txn->status != TXN_PREPARED)
			continue;
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &txn->stmts, next) {
			if (stmt->space != space || stmt->engine_savepoint == NULL)
				continue;
			struct memtx_build_writer *writer =
				xregion_alloc_object(&in_txn()->region,
						     struct memtx_build_writer);
			trigger_create(&writer->on_rollback,
				       memtx_build_on_writer_rollback,
				       rolled_back, NULL);
			txn_on_rollback(txn, &writer->on_rollback);
			writer->next = writers;
			writers = writer;
			break;
		}
	}
	return writers;
}

static int
memtx_space_build_index(struct space *src_space, struct index *new_index,
			struct tuple_format *new_format,
			bool check_unique_constraint)
{
	/* In memtx unique check comes for free so we never skip it. */
	(void)check_unique_constraint;

	struct txn *txn = in_txn();
	/**
	 * If it's a secondary key, and we're not building them
	 * yet (i.e. it's snapshot recovery for memtx), do nothing.
	 */
	if (new_index->def->iid != 0) {
		struct memtx_space *memtx_space;
		memtx_space = (struct memtx_space *)src_space;
		if (!(memtx_space->replace == memtx_space_replace_all_keys))
			return 0;
	}
	struct index *pk = index_find(src_space, 0);
	if (pk == NULL)
		return -1;
	if (index_size(pk) == 0)
		return memtx_space_check_vector_build(src_space, new_index);

	struct errinj *inj = errinj(ERRINJ_BUILD_INDEX, ERRINJ_INT);
	if (inj != NULL && inj->iparam == (int)new_index->def->iid) {
		diag_set(ClientError, ER_INJECTION, "build index");
		return -1;
	}

	if (txn_check_singlestatement(txn, "index build") != 0)
		return -1;

	/*
	 * If we insert a tuple during index being built, new tuple will or
	 * will not be inserted in index depending on result of lexicographical
	 * comparison with tuple which was inserted into new index last.
	 * The problem is HASH index is unordered, so background
	 * build will not work properly if primary key is HASH index.
	 */
	bool can_yield = pk->def->type != HASH;

	inj = errinj(ERRINJ_BUILD_INDEX_DISABLE_YIELD, ERRINJ_BOOL);
	if (inj != NULL && inj->bparam == true)
		can_yield = false;
	bool is_vector = new_index->def->type == VECTOR;
	if (is_vector && !can_yield) {
		diag_set(ClientError, ER_UNSUPPORTED, "VECTOR index",
			 "building on a populated space without yielding");
		return -1;
	}
	struct iterator *it = index_create_iterator(pk, ITER_ALL, NULL, 0);
	if (it == NULL)
		return -1;
	struct memtx_engine *memtx = (struct memtx_engine *)src_space->engine;
	struct memtx_ddl_state state;
	struct trigger on_replace;
	struct memtx_build_writer *writers = NULL;
	bool writer_rolled_back = false;
	/*
	 * Create trigger and initialize ddl state
	 * if build in background is enabled.
	 */
	if (can_yield) {
		state.index = new_index;
		state.format = new_format;
		state.cmp_def = pk->def->key_def;
		state.rc = 0;
		diag_create(&state.diag);
		rlist_create(&state.stmt_triggers);

		trigger_create(&on_replace, memtx_build_on_replace, &state,
			       NULL);
		/*
		 * If MVCC is enabled, all concurrent writes that we haven't
		 * read will be conflicted, so we don't need to set the trigger.
		 * Moreover, concurrent transaction can be rolled back much
		 * later than the index will be built so the memtx_ddl_state
		 * will be invalid in this case since it's allocated on stack
		 * of this function.
		 */
		if (!memtx_tx_manager_use_mvcc_engine) {
			trigger_add(&src_space->on_replace, &on_replace);
			if (is_vector)
				writers = memtx_build_watch_writers(
					src_space, &writer_rolled_back);
		}
	}

	/*
	 * The index has to be built tuple by tuple, since
	 * there is no guarantee that all tuples satisfy
	 * new index' constraints. If any tuple can not be
	 * added to the index (insufficient number of fields,
	 * etc., the build is aborted.
	 */
	/* Build the new index. */
	int rc;
	struct tuple *tuple;
	size_t count = 0;
	bool online_vector = is_vector && memtx->state == MEMTX_OK;
	int64_t deadline = online_vector ?
			   clock_monotonic64() + vector_build_slice_ns : 0;
	while ((rc = iterator_next_internal(it, &tuple)) == 0 &&
	       tuple != NULL) {
		struct key_def *key_def = new_index->def->key_def;
		if (!tuple_format_is_compatible_with_key_def(tuple_format(tuple),
							     key_def)) {
			rc = -1;
			break;
		}
		/*
		 * Check that the tuple is OK according to the
		 * new format.
		 */
		rc = memtx_tuple_validate(new_format, tuple);
		if (rc != 0)
			break;
		/*
		 * @todo: better message if there is a duplicate.
		 */
		rc = memtx_index_replace(new_index, NULL, tuple, DUP_INSERT,
					 NULL);
		if (rc != 0)
			break;
		ERROR_INJECT_DOUBLE(ERRINJ_BUILD_INDEX_TIMEOUT, inj->dparam > 0,
				    thread_sleep(inj->dparam));
		/*
		 * All tuples stored in a memtx space must be
		 * referenced by the primary index.
		 */
		if (new_index->def->iid == 0)
			tuple_ref(tuple);
		/*
		 * Do not build index in background
		 * if the feature is disabled.
		 */
		if (!can_yield)
			continue;
		/*
		 * Remember the latest inserted tuple to
		 * avoid processing yet to be added tuples
		 * in on_replace triggers.
		 */
		state.cursor = tuple;
		tuple_ref(state.cursor);
		if (online_vector) {
			if (clock_monotonic64() >= deadline) {
				fiber_sleep(0);
				deadline = clock_monotonic64() +
					   vector_build_slice_ns;
			}
		} else if (++count % MEMTX_DDL_YIELD_LOOPS == 0 &&
			   memtx->state == MEMTX_OK) {
			fiber_sleep(0);
		}
		/*
		 * Sleep after at least one tuple is inserted to test
		 * on_replace triggers for index build.
		 */
		ERROR_INJECT_YIELD(ERRINJ_BUILD_INDEX_DELAY);
		tuple_unref(state.cursor);
		if (fiber_is_cancelled()) {
			diag_set(FiberIsCancelled);
			rc = -1;
			break;
		}
		/*
		 * The on_replace trigger may have failed
		 * during the yield.
		 */
		if (state.rc != 0) {
			rc = -1;
			diag_move(&state.diag, diag_get());
			break;
		}
		if (writer_rolled_back) {
			diag_set(ClientError, ER_TRANSACTION_CONFLICT);
			rc = -1;
			break;
		}
	}
	iterator_delete(it);
	if (can_yield) {
		for (; writers != NULL; writers = writers->next)
			trigger_clear(&writers->on_rollback);
		struct memtx_build_stmt_trigger *trg;
		rlist_foreach_entry(trg, &state.stmt_triggers, in_state) {
			trigger_clear(&trg->on_rollback);
			trigger_clear(&trg->on_commit);
		}
		diag_destroy(&state.diag);
		trigger_clear(&on_replace);
	}
	if (rc != 0)
		return rc;
	return memtx_space_check_vector_build(src_space, new_index);
}

static int
memtx_space_prepare_alter(struct space *old_space, struct space *new_space)
{
	struct memtx_space *old_memtx_space = (struct memtx_space *)old_space;
	struct memtx_space *new_memtx_space = (struct memtx_space *)new_space;

	if (memtx_space_bsize(old_space) != 0 &&
	    space_is_data_temporary(old_space) !=
	    space_is_data_temporary(new_space)) {
		diag_set(ClientError, ER_ALTER_SPACE, old_space->def->name,
			 "can not change data-temporariness on a non-empty "
			 "space");
		return -1;
	}

	new_memtx_space->replace = old_memtx_space->replace;
	return 0;
}

/**
 * Copy memory usage statistics to the newly altered space from the old space.
 * In case of DropIndex or TruncateIndex alter operations, the new space will be
 * empty, and tuple statistics must not be copied.
 */
static void
memtx_space_finish_alter(struct space *old_space, struct space *new_space)
{
	struct memtx_space *old_memtx_space = (struct memtx_space *)old_space;
	struct memtx_space *new_memtx_space = (struct memtx_space *)new_space;

	bool is_empty = new_space->index_count == 0 ||
			index_size(new_space->index[0]) == 0;
	if (!is_empty) {
		new_memtx_space->tuple_stat[TUPLE_ARENA_MEMTX] =
			old_memtx_space->tuple_stat[TUPLE_ARENA_MEMTX];
		new_memtx_space->tuple_stat[TUPLE_ARENA_MALLOC] =
			old_memtx_space->tuple_stat[TUPLE_ARENA_MALLOC];
	}
}

/**
 * Invalidate the space in transaction manager.
 */
static void
memtx_space_invalidate(struct space *space)
{
	/*
	 * Abort all concurrent transactions and invalidate space in MVCC
	 * only if it is enabled. Otherwise, there is no need to abort
	 * anything since memtx transactions don't yield without MVCC.
	 */
	if (memtx_tx_manager_use_mvcc_engine)
		memtx_tx_invalidate_space(space, in_txn());
}

/* }}} DDL */

static const struct space_vtab memtx_space_vtab = {
	/* .destroy = */ memtx_space_destroy,
	/* .bsize = */ memtx_space_bsize,
	/* .execute_replace = */ memtx_space_execute_replace,
	/* .execute_delete = */ memtx_space_execute_delete,
	/* .execute_update = */ memtx_space_execute_update,
	/* .execute_upsert = */ memtx_space_execute_upsert,
	/* .execute_insert_arrow = */ generic_space_execute_insert_arrow,
	/* .execute_delete_range = */ memtx_space_execute_delete_range,
	/* .ephemeral_replace = */ memtx_space_ephemeral_replace,
	/* .ephemeral_delete = */ memtx_space_ephemeral_delete,
	/* .ephemeral_rowid_next = */ memtx_space_ephemeral_rowid_next,
	/* .init_system_space = */ memtx_init_system_space,
	/* .init_ephemeral_space = */ memtx_init_ephemeral_space,
	/* .check_index_def = */ memtx_space_check_index_def,
	/* .create_index = */ memtx_space_create_index,
	/* .add_primary_key = */ memtx_space_add_primary_key,
	/* .drop_primary_key = */ memtx_space_drop_primary_key,
	/* .check_format  = */ memtx_space_check_format,
	/* .build_index = */ memtx_space_build_index,
	/* .swap_index = */ generic_space_swap_index,
	/* .prepare_alter = */ memtx_space_prepare_alter,
	/* .finish_alter = */ memtx_space_finish_alter,
	/* .prepare_upgrade = */ memtx_space_prepare_upgrade,
	/* .invalidate = */ memtx_space_invalidate,
};

struct space *
memtx_space_new(struct memtx_engine *memtx,
		struct space_def *def, struct rlist *key_list)
{
	struct memtx_space *memtx_space = malloc(sizeof(*memtx_space));
	if (memtx_space == NULL) {
		diag_set(OutOfMemory, sizeof(*memtx_space),
			 "malloc", "struct memtx_space");
		return NULL;
	}

	/* Create a format from key and field definitions. */
	int key_count = 0;
	size_t region_svp = region_used(&fiber()->gc);
	struct key_def **keys = index_def_to_key_def(key_list, &key_count);
	struct tuple_format *format =
		space_tuple_format_new(&memtx_tuple_format_vtab,
				       memtx, keys, key_count, def);
	region_truncate(&fiber()->gc, region_svp);
	if (format == NULL) {
		free(memtx_space);
		return NULL;
	}
	tuple_format_ref(format);

	if (space_create((struct space *)memtx_space, (struct engine *)memtx,
			 &memtx_space_vtab, def, key_list, format) != 0) {
		tuple_format_unref(format);
		free(memtx_space);
		return NULL;
	}

	/* Format is now referenced by the space. */
	tuple_format_unref(format);

	memset(&memtx_space->tuple_stat, 0, sizeof(memtx_space->tuple_stat));
	rlist_create(&memtx_space->readers);
	memtx_space->rowid = 0;
	memtx_space->replace = memtx_space_replace_no_keys;
	return (struct space *)memtx_space;
}
