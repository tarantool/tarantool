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
#include "txn.h"
#include "replication.h"
#include "memtx_tx.h"
#include "txn_limbo.h"
#include "engine.h"
#include "tuple.h"
#include "journal.h"
#include <fiber.h>
#include "xrow.h"
#include "errinj.h"
#include "iproto_constants.h"
#include "box.h"
#include "session.h"
#include "wal_ext.h"
#include "rmean.h"

double too_long_threshold;

/**
 * Incremental counter for psn (prepare sequence number) of a transaction.
 * The next prepared transaction will get psn == txn_next_psn++.
 * See also struct txn::psn.
 */
int64_t txn_next_psn = TXN_MIN_PSN;

/** Oldest read view compatible with the published schema. */
static int64_t txn_schema_psn = TXN_MIN_PSN;

enum txn_isolation_level txn_default_isolation = TXN_ISOLATION_BEST_EFFORT;

const char *txn_isolation_level_strs[txn_isolation_level_MAX] = {
	"DEFAULT",
	"READ_COMMITTED",
	"READ_CONFIRMED",
	"BEST_EFFORT",
	"LINEARIZABLE",
};

const char *txn_isolation_level_aliases[txn_isolation_level_MAX] = {
	"default",
	"read-committed",
	"read-confirmed",
	"best-effort",
	"linearizable"
};

/* Txn cache. */
static STAILQ(txn_cache);

RLIST_HEAD(txns);

static int
txn_on_stop(struct trigger *trigger, void *event);

static int
txn_on_yield(struct trigger *trigger, void *event);

/** String representation of enum tx_alloc_type. */
const char *tx_alloc_type_strs[TX_ALLOC_TYPE_MAX] = {
	"statements",
	"user",
	"system",
};

/** Objects for tx_region_alloc_object method. */
enum tx_alloc_object {
	/**
	 * Object of type struct txn_stmt.
	 */
	TX_OBJECT_STMT = 0,
	/**
	 * Object of type struct xrow_header.
	 */
	TX_OBJECT_XROW_HEADER = 1,
	/**
	 * Object of type struct trigger.
	 */
	TX_OBJECT_TRIGGER = 2,
	/**
	 * Object of type struct ev_timer.
	 */
	TX_OBJECT_EV_TIMER = 3,
	TX_OBJECT_MAX = 4,
};

/**
 * Reset txn's alloc_stats.
 */
static inline void
txn_reset_stats(struct txn *txn)
{
	memset(txn->alloc_stats, 0, sizeof(txn->alloc_stats));
}

/**
 * Collect allocation statistics.
 */
static inline void
tx_track_allocation(struct txn *txn, size_t size, enum tx_alloc_type type)
{
	assert(type < TX_ALLOC_TYPE_MAX);
	assert(txn != NULL);
	assert(txn->alloc_stats != NULL);
	/* Check if txn region is not released. */
	assert(txn->acquired_region_used == 0);

	txn->alloc_stats[type] += size;
}

/**
 * Choose tx_alloc_type for alloc_obj.
 */
static inline enum tx_alloc_type
tx_region_object_to_type(enum tx_alloc_object alloc_obj)
{
	enum tx_alloc_type alloc_type = TX_ALLOC_TYPE_MAX;
	switch (alloc_obj) {
	case TX_OBJECT_STMT:
		alloc_type = TX_ALLOC_STMT;
		break;
	case TX_OBJECT_XROW_HEADER:
	case TX_OBJECT_TRIGGER:
	case TX_OBJECT_EV_TIMER:
		alloc_type = TX_ALLOC_SYSTEM;
		break;
	default:
		unreachable();
	};
	assert(alloc_type < TX_ALLOC_TYPE_MAX);
	return alloc_type;
}

/**
 * Alloc object on region. Pass object as enum tx_alloc_object.
 * Use this method to track txn's allocations!
 */
static inline void *
tx_region_alloc_object(struct txn *txn, enum tx_alloc_object alloc_obj,
		       size_t *size)
{
	size_t alloc_size = 0;
	void *alloc = NULL;
	enum tx_alloc_type alloc_type = tx_region_object_to_type(alloc_obj);
	switch (alloc_obj) {
	case TX_OBJECT_STMT:
		alloc = region_alloc_object(&txn->region,
					    struct txn_stmt, &alloc_size);
		break;
	case TX_OBJECT_TRIGGER:
		alloc = region_alloc_object(&txn->region,
					    struct trigger, &alloc_size);
		break;
	case TX_OBJECT_XROW_HEADER:
		alloc = region_alloc_object(&txn->region,
					    struct xrow_header, &alloc_size);
		break;
	case TX_OBJECT_EV_TIMER:
		alloc = region_alloc_object(&txn->region,
					    struct ev_timer, &alloc_size);
		break;
	default:
		unreachable();
	}
	assert(alloc_type < TX_ALLOC_TYPE_MAX);
	*size = alloc_size;
	if (alloc != NULL)
		tx_track_allocation(txn, alloc_size, alloc_type);
	return alloc;
}

/**
 * Tx_region method for aligned allocations of arbitrary size.
 * You must pass allocation type explicitly to categorize an allocation.
 * Use this method to track txn's allocations!
 */
static inline void *
tx_region_aligned_alloc(struct txn *txn, size_t size, size_t alignment,
			size_t alloc_type)
{
	void *allocation = region_aligned_alloc(&txn->region, size, alignment);
	if (allocation != NULL)
		tx_track_allocation(txn, size, alloc_type);
	return allocation;
}

struct region *
tx_region_acquire(struct txn *txn)
{
	assert(txn != NULL);
	assert(txn->acquired_region_used == 0);

	struct region *txn_region = &txn->region;
	txn->acquired_region_used = region_used(txn_region);
	return txn_region;
}

void
tx_region_release(struct txn *txn, enum tx_alloc_type alloc_type)
{
	assert(txn != NULL);
	assert(alloc_type < TX_ALLOC_TYPE_MAX);
	assert(txn->acquired_region_used != 0);

	size_t taken_region_used = region_used(&txn->region);
	assert(taken_region_used >= txn->acquired_region_used);
	size_t new_alloc_size = taken_region_used - txn->acquired_region_used;
	txn->acquired_region_used = 0;
	if (new_alloc_size > 0)
		tx_track_allocation(txn, new_alloc_size, alloc_type);
}

static inline void
txn_set_timeout(struct txn *txn, double timeout)
{
	assert(timeout > 0);
	txn->timeout = timeout;
}

static int
txn_add_redo(struct txn *txn, struct txn_stmt *stmt, struct request *request)
{
	/* Create a redo log row. */
	size_t size;
	struct xrow_header *row;
	row = tx_region_alloc_object(txn, TX_OBJECT_XROW_HEADER, &size);
	if (row == NULL) {
		diag_set(OutOfMemory, size, "tx_region_alloc_object", "row");
		return -1;
	}
	if (request->header != NULL) {
		*row = *request->header;
	} else {
		/* Initialize members explicitly to save time on memset() */
		row->type = request->type;
		row->replica_id = 0;
		row->lsn = 0;
		row->sync = 0;
		row->tm = 0;
		row->flags = 0;
		row->stream_id = 0;
		row->audit_context = NULL;
		row->audit_context_len = 0;
		row->header = NULL;
		row->header_end = NULL;
	}
	/*
	 * Group ID should be set both for requests not having a
	 * header, and for the ones who have it. This is because
	 * even if a request has a header, the group id could be
	 * omitted in it, and is default - 0. Even if the space's
	 * real group id is different. A recovered NOP has no space, but
	 * must retain its header group: a local LSN cannot acknowledge
	 * the instance's global synchronous replication clock.
	 */
	struct space *space = stmt->space;
	if (space != NULL)
		row->group_id = space_group_id(space);
	else if (request->header == NULL)
		row->group_id = GROUP_DEFAULT;
	if (space != NULL && space->wal_ext != NULL)
		space_wal_ext_process_request(space->wal_ext, stmt, request);
	struct region *txn_region = tx_region_acquire(txn);
	xrow_encode_dml(request, txn_region, row->body, &row->bodycnt);
	tx_region_release(txn, TX_ALLOC_SYSTEM);
	stmt->row = row;
	return 0;
}

/** Initialize a new stmt object within txn. */
static struct txn_stmt *
txn_stmt_new(struct txn *txn, uint16_t type)
{
	size_t size;
	struct txn_stmt *stmt;
	stmt = tx_region_alloc_object(txn, TX_OBJECT_STMT, &size);
	if (stmt == NULL) {
		diag_set(OutOfMemory, size, "tx_region_alloc_object", "stmt");
		return NULL;
	}

	/* Initialize members explicitly to save time on memset() */
	stmt->txn = in_txn();
	stmt->engine = NULL;
	stmt->space = NULL;
	stmt->old_tuple = NULL;
	stmt->new_tuple = NULL;
	stmt->min_key = NULL;
	stmt->max_key = NULL;
	stmt->index_id = 0;
	stmt->add_story = NULL;
	stmt->del_stories = NULL;
	stmt->engine_savepoint = NULL;
	stmt->row = NULL;
	stmt->has_triggers = false;
	stmt->is_own_delete = false;
	stmt->type = type;
	return stmt;
}

static inline void
txn_stmt_destroy(struct txn_stmt *stmt)
{
	assert(stmt->add_story == NULL && stmt->del_stories == NULL);

	if (stmt->has_triggers) {
		trigger_destroy(&stmt->on_rollback);
		trigger_destroy(&stmt->on_prepare);
	}
	if (stmt->old_tuple != NULL)
		tuple_unref(stmt->old_tuple);
	if (stmt->new_tuple != NULL)
		tuple_unref(stmt->new_tuple);
	if (stmt->engine_savepoint != NULL)
		engine_destroy_savepoint(stmt->engine, stmt->engine_savepoint);
}

/*
 * Run the statement's rollback triggers and undo changes done by the statement.
 *
 * Logically, we call triggers after running statements. These triggers can
 * make significant changes (for instance, DDL triggers), so, for consistency,
 * we should call the statement's `on_rollback` triggers before rolling back
 * the corresponding statement.
 *
 * Note, a trigger set by a particular statement must be run right
 * before the statement is rolled back, because rollback triggers
 * installed by DDL statements restore the schema cache, which is
 * necessary to roll back previous statements. For example, to roll
 * back a DML statement applied to a space whose index is dropped
 * later in the same transaction, we must restore the dropped index
 * first.
 */
static void
txn_rollback_one_stmt(struct txn *txn, struct txn_stmt *stmt)
{
	/*
	 * The on_rollback triggers may allocate memory (the index-build
	 * triggers apply the statement to the index being built), and rollback
	 * must not fail, so the allocation allowance covers them too.
	 */
	txn_set_flags(txn, TXN_STMT_ROLLBACK);
	if (stmt->has_triggers && trigger_run(&stmt->on_rollback, stmt) != 0) {
		diag_log();
		panic("statement rollback trigger failed");
	}
	if (stmt->engine != NULL && stmt->space != NULL)
		engine_rollback_statement(stmt->engine, txn, stmt);
	txn_clear_flags(txn, TXN_STMT_ROLLBACK);
}

/*
 * Determine which row counts in @a txn need updating based on @a stmt.
 * Row counts are either increasing or decreasing by 1.
 */
static void
txn_update_row_counts(struct txn *txn, struct txn_stmt *stmt, int ofs)
{
	if (stmt->row->replica_id == 0) {
		assert(ofs > 0 || stmt->txn->n_new_rows > 0);
		txn->n_new_rows += ofs;
		if (stmt->row->group_id == GROUP_LOCAL)
			txn->n_local_rows += ofs;

	} else {
		assert(ofs > 0 || stmt->txn->n_applier_rows > 0);
		txn->n_applier_rows += ofs;
	}
}

/**
 * Rollback all statements of `txn' newer than `svp', and run `on_rollback'
 * triggers if `run_triggers' is true.
 * The statements are rolled back in reverse order.
 */
static void
txn_rollback_to_svp(struct txn *txn, struct stailq_entry *svp,
		    bool run_triggers)
{
	struct txn_stmt *stmt;
	struct stailq rollback;
	stailq_cut_tail(&txn->stmts, svp, &rollback);
	stailq_reverse(&rollback);
	if (run_triggers) {
		if (txn_has_flag(txn, TXN_HAS_TRIGGERS)) {
			stmt = stailq_first_entry(&rollback, struct txn_stmt,
						  next);
			if (trigger_run(&txn->on_rollback, stmt) != 0) {
				diag_log();
				panic("transaction rollback trigger failed");
			}
		}
		if (txn_event_on_rollback_to_svp_run_triggers(txn,
							      &rollback) != 0)
			diag_log();
	}
	stailq_foreach_entry(stmt, &rollback, next) {
		txn_rollback_one_stmt(txn, stmt);
		if (stmt->row != NULL)
			txn_update_row_counts(txn, stmt, -1);
		txn_stmt_destroy(stmt);
		stmt->space = NULL;
		stmt->row = NULL;
	}
}

/*
 * Return a txn from cache or create a new one if cache is empty.
 */
inline static struct txn *
txn_new(void)
{
	if (!stailq_empty(&txn_cache))
		return stailq_shift_entry(&txn_cache, struct txn, in_txn_cache);

	/* Create a region. */
	struct region region;
	region_create(&region, &cord()->slabc);

	/* Place txn structure on the region. */
	int size;
	struct txn *txn = region_alloc_object(&region, struct txn, &size);
	if (txn == NULL) {
		diag_set(OutOfMemory, size, "region_alloc_object", "txn");
		return NULL;
	}
	assert(region_used(&region) == sizeof(*txn));
	txn_reset_stats(txn);
	txn->region = region;
	rlist_create(&txn->read_set);
	rlist_create(&txn->point_holes_list);
	rlist_create(&txn->gap_list);
	rlist_create(&txn->in_read_view_txs);
	rlist_create(&txn->in_txns);
	txn->space_on_replace_triggers_depth = 0;
	txn->acquired_region_used = 0;
	txn->limbo_entry = NULL;
	return txn;
}

void
txn_free(struct txn *txn)
{
	assert(txn->limbo_entry == NULL);
	assert(txn->index_build_keys == NULL);
	if (txn->rollback_timer != NULL)
		ev_timer_stop(loop(), txn->rollback_timer);
	memtx_tx_clean_txn(txn);
	struct txn_stmt *stmt;
	stailq_foreach_entry(stmt, &txn->stmts, next)
		txn_stmt_destroy(stmt);

	/* Truncate region up to struct txn size. */
	txn_reset_stats(txn);
	rlist_del(&txn->in_txns);
	region_truncate(&txn->region, sizeof(struct txn));
	stailq_add(&txn_cache, &txn->in_txn_cache);
}

void
diag_set_txn_sign_detailed(const char *file, unsigned line, int64_t signature)
{
	if (signature >= JOURNAL_ENTRY_ERR_MIN)
		return diag_set_journal_res_detailed(file, line, signature);
	switch(signature) {
	case TXN_SIGNATURE_ROLLBACK:
		diag_set_detailed(file, line, ClientError, ER_TXN_ROLLBACK);
		return;
	case TXN_SIGNATURE_QUORUM_TIMEOUT:
		diag_set_detailed(file, line, ClientError,
				  ER_SYNC_QUORUM_TIMEOUT);
		return;
	case TXN_SIGNATURE_SYNC_ROLLBACK:
		diag_set_detailed(file, line, ClientError, ER_SYNC_ROLLBACK);
		return;
	case TXN_SIGNATURE_ABORT:
		if (diag_is_empty(diag_get()))
			panic("Tried to get an absent transaction error");
		return;
	}
	panic("Transaction signature %lld can't be converted to an error "
	      "at %s:%u", (long long)signature, file, line);
}

struct txn *
txn_begin(void)
{
	static int64_t tsn = 0;
	assert(! in_txn());
	struct txn *txn = txn_new();
	if (txn == NULL)
		return NULL;

	/* Initialize members explicitly to save time on memset() */
	rlist_add_tail_entry(&txns, txn, in_txns);
	stailq_create(&txn->stmts);
	txn->n_new_rows = 0;
	txn->n_local_rows = 0;
	txn->n_applier_rows = 0;
	txn->flags = 0;
	txn->in_sub_stmt = 0;
	txn->id = ++tsn;
	txn->psn = 0;
	txn->rv_psn = 0;
	txn->status = TXN_INPROGRESS;
	txn->isolation = txn_default_isolation;
	txn->signature = TXN_SIGNATURE_UNKNOWN;
	memset(&txn->engines, 0, sizeof(txn->engines));
	memset(&txn->engines_tx, 0, sizeof(txn->engines_tx));
	txn->index_build_keys = NULL;
	txn->is_schema_changed = false;
	rlist_create(&txn->savepoints);
	txn->fiber = NULL;
	txn->timeout = TIMEOUT_INFINITY;
	txn->rollback_timer = NULL;
	fiber_set_txn(fiber(), txn);
	trigger_create(&txn->fiber_on_yield, txn_on_yield, NULL, NULL);
	trigger_add(&fiber()->on_yield, &txn->fiber_on_yield);
	trigger_create(&txn->fiber_on_stop, txn_on_stop, NULL, NULL);
	trigger_add(&fiber()->on_stop, &txn->fiber_on_stop);
	for (size_t i = 0; i < lengthof(txn->txn_events); i++)
		txn_event_init(&txn->txn_events[i]);
	/*
	 * By default, all transactions may yield.
	 * It's a responsibility of an engine to disable yields
	 * if they are not supported.
	 */
	txn_set_flags(txn, TXN_CAN_YIELD);
	/*
	 * By default, all transactions support MVCC. Any engine without
	 * ENGINE_SUPPORTS_MVCC will unset this flag.
	 */
	txn_set_flags(txn, TXN_SUPPORTS_MVCC);
	memtx_tx_register_txn(txn);
	rmean_collect(rmean_box, IPROTO_BEGIN, 1);
	return txn;
}

int
txn_begin_in_engine(struct engine *engine, struct txn *txn)
{
	if (engine->flags & ENGINE_BYPASS_TX)
		return 0;
	assert(engine->id < MAX_TX_ENGINE_COUNT);
	if (txn->engines[engine->id] != NULL) {
		assert(txn_has_flag(txn, TXN_IS_STARTED_IN_ENGINE));
		assert(txn->engines[engine->id] == engine);
		return 0;
	}
	bool has_mvcc = (engine->flags & ENGINE_SUPPORTS_MVCC) != 0;
	if (unlikely(!txn_has_flag(txn, TXN_IS_INDEX_BUILD) &&
		     txn_has_flag(txn, TXN_IS_STARTED_IN_ENGINE) &&
		     txn_has_flag(txn, TXN_SUPPORTS_MVCC) != has_mvcc)) {
		struct engine *other = NULL;
		for (int i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
			if (txn->engines[i] != NULL &&
			    !(txn->engines[i]->flags &
			      ENGINE_SUPPORTS_MVCC) == has_mvcc) {
				other = txn->engines[i];
				break;
			}
		}
		assert(other != NULL);
		struct engine *engine_without_mvcc, *engine_with_mvcc;
		if (has_mvcc) {
			engine_with_mvcc = engine;
			engine_without_mvcc = other;
		} else {
			engine_with_mvcc = other;
			engine_without_mvcc = engine;
		}
		diag_set(ClientError, ER_MVCC_UNAVAILABLE,
			 engine_without_mvcc->name, engine_with_mvcc->name);
		return -1;
	}
	engine_begin(engine, txn);
	txn->engines[engine->id] = engine;
	txn_set_flags(txn, TXN_IS_STARTED_IN_ENGINE);
	if (!has_mvcc && !txn_has_flag(txn, TXN_IS_INDEX_BUILD))
		txn_clear_flags(txn, TXN_SUPPORTS_MVCC);
	return 0;
}

int
txn_begin_stmt(struct txn *txn, struct space *space, uint16_t type)
{
	assert(txn == in_txn());
	assert(txn != NULL);
	assert(!txn_has_flag(txn, TXN_IS_INDEX_BUILD) ||
	       (space != NULL && space->def->id == BOX_INDEX_LOCAL_ID));
	assert(!txn_has_flag(txn, TXN_STMT_ROLLBACK));
	if (txn->in_sub_stmt > TXN_SUB_STMT_MAX) {
		diag_set(ClientError, ER_SUB_STMT_MAX);
		return -1;
	}

	if (txn->status == TXN_IN_READ_VIEW)
		txn_abort_with_conflict(txn);

	if (txn_check_can_continue(txn) != 0)
		return -1;

	struct txn_stmt *stmt = txn_stmt_new(txn, type);
	if (stmt == NULL)
		return -1;

	/* Set the savepoint for statement rollback. */
	txn->sub_stmt_begin[txn->in_sub_stmt] = stailq_last(&txn->stmts);
	txn->in_sub_stmt++;
	stailq_add_tail_entry(&txn->stmts, stmt, next);

	if (space == NULL)
		return 0;

	if (txn_check_space(txn, space) != 0)
		goto fail;

	struct engine *engine = space->engine;
	if (txn_begin_in_engine(engine, txn) != 0)
		goto fail;

	if (engine_begin_statement(engine, txn) != 0)
		goto fail;

	stmt->engine = engine;
	stmt->space = space;
	return 0;
fail:
	txn_rollback_stmt(txn);
	return -1;
}

bool
txn_is_distributed(struct txn *txn)
{
	assert(txn == in_txn());
	/**
	 * Transaction has both new and applier rows, and some of
	 * the new rows need to be replicated back to the
	 * server of transaction origin.
	 */
	return (txn->n_new_rows > 0 && txn->n_applier_rows > 0 &&
		txn->n_new_rows != txn->n_local_rows);
}

/**
 * End a statement.
 */
int
txn_commit_stmt(struct txn *txn, struct request *request)
{
	assert(txn->in_sub_stmt > 0);
	assert(!txn_has_flag(txn, TXN_STMT_ROLLBACK));
	/*
	 * Run on_replace triggers. For now, disallow mutation
	 * of tuples in the trigger.
	 */
	struct txn_stmt *stmt = txn_current_stmt(txn);

	/*
	 * Create WAL record for the write requests in
	 * non-data-temporary spaces. stmt->space can be NULL for
	 * IRPOTO_NOP or IPROTO_RAFT_CONFIRM.
	 */
	if (stmt->space == NULL || !space_is_data_temporary(stmt->space)) {
		if (txn_add_redo(txn, stmt, request) != 0)
			goto fail;
		assert(stmt->row != NULL);
		txn_update_row_counts(txn, stmt, 1);
	}
	/*
	 * If there are transactional event triggers set on `stmt->space', save
	 * them in the `txn' for further running, to avoid another loop through
	 * all the statements on commit/rollback of the transaction.
	 */
	if (stmt->space != NULL) {
		for (size_t i = 0; i < lengthof(txn->txn_events); i++)
			txn_event_add_space(txn, stmt->space, i);
	}
	/*
	 * If there are triggers, and they are not disabled, and
	 * the statement found any rows, run triggers.
	 * XXX:
	 * - vinyl doesn't set old/new tuple, so triggers don't
	 *   work for it
	 * - perhaps we should run triggers even for deletes which
	 *   doesn't find any rows
	 *
	 * The DELETE_RANGE request doesn't set old/new tuples, but
	 * we have to run the on_replace trigger on it too in order
	 * to support it during a background index build.
	 */
	if (stmt->space != NULL && stmt->space->run_triggers &&
	    (stmt->old_tuple || stmt->new_tuple ||
	     stmt->type == IPROTO_DELETE_RANGE)) {
		if (space_has_on_replace_triggers(stmt->space)) {
			txn->space_on_replace_triggers_depth++;
			int rc = space_on_replace(stmt->space, stmt);
			txn->space_on_replace_triggers_depth--;
			if (rc != 0)
				goto fail;
			assert(txn->in_sub_stmt > 0);
		}
	}
	--txn->in_sub_stmt;
	return 0;
fail:
	txn_rollback_stmt(txn);
	return -1;
}

/* A helper function to process on_wal_write triggers. */
static void
txn_run_wal_write_triggers(struct txn *txn)
{
	/* Is zero during recovery. */
	assert(txn->signature >= 0);
	if (trigger_run(&txn->on_wal_write, txn) != 0) {
		/*
		 * As transaction couldn't handle a trigger error so
		 * there is no option except panic.
		 */
		diag_log();
		unreachable();
		panic("wal_write trigger failed");
	}
	/* WAL write happens only once. */
	trigger_destroy(&txn->on_wal_write);
}

/**
 * If there is no fiber waiting for the transaction then the
 * transaction could be safely freed. In the opposite case the
 * owner fiber is in duty to free this transaction.
 */
static void
txn_free_or_wakeup(struct txn *txn)
{
	if (txn->fiber == NULL)
		txn_free(txn);
	else {
		txn_set_flags(txn, TXN_IS_DONE);
		fiber_wakeup(txn->fiber);
	}
}

void
txn_complete_fail(struct txn *txn)
{
	assert(!txn_has_flag(txn, TXN_IS_DONE));
	assert(txn->signature < 0);
	assert(txn->signature != TXN_SIGNATURE_UNKNOWN);
	assert(in_txn() == txn);
	if (txn->limbo_entry != NULL) {
		assert(txn_has_flag(txn, TXN_WAIT_SYNC));
		txn_limbo_abort(&txn_limbo, txn->limbo_entry);
		txn->limbo_entry = NULL;
	}
	txn->status = TXN_ABORTED;
	txn_set_flags(txn, TXN_IS_ROLLED_BACK);
	struct txn_stmt *stmt;
	stailq_reverse(&txn->stmts);
	stailq_foreach_entry(stmt, &txn->stmts, next)
		txn_rollback_one_stmt(txn, stmt);
	for (size_t i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
		if (txn->engines[i] != NULL)
			engine_rollback(txn->engines[i], txn);
	}
	if (txn_has_flag(txn, TXN_HAS_TRIGGERS)) {
		if (trigger_run(&txn->on_rollback, txn_first_stmt(txn)) != 0) {
			diag_log();
			panic("transaction rollback trigger failed");
		}
		/* Can't rollback more than once. */
		trigger_destroy(&txn->on_rollback);
		/* Commit won't happen after rollback. */
		trigger_destroy(&txn->on_commit);
	}
	if (txn_event_on_rollback_run_triggers(txn) != 0)
		diag_log();
	txn_free_or_wakeup(txn);
	rmean_collect(rmean_box, IPROTO_ROLLBACK, 1);
}

void
txn_complete_success(struct txn *txn)
{
	assert(!txn_has_flag(txn, TXN_IS_DONE));
	assert(!txn_has_flag(txn, TXN_WAIT_SYNC));
	assert(txn->signature >= 0);
	assert(in_txn() == txn);
#ifndef NDEBUG
	struct txn_stmt *stmt;
	stailq_foreach_entry(stmt, &txn->stmts, next)
		assert(!stmt->has_triggers || rlist_empty(&stmt->on_commit));
#endif
	txn->status = TXN_COMMITTED;
	for (size_t i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
		if (txn->engines[i] != NULL)
			engine_commit(txn->engines[i], txn);
	}
	/*
	 * Run before internal triggers which destroy old space if this is
	 * DDL changing space.
	 */
	if (txn_event_on_commit_run_triggers(txn) != 0)
		diag_log();
	if (txn_has_flag(txn, TXN_HAS_TRIGGERS)) {
		/*
		 * Commit triggers must be run in the same order they were added
		 * so that a trigger sees the changes done by previous triggers
		 * (this is vital for DDL).
		 */
		if (trigger_run_reverse(&txn->on_commit,
					txn_first_stmt(txn)) != 0) {
			diag_log();
			panic("transaction commit trigger failed");
		}
		/* Can't commit more than once. */
		trigger_destroy(&txn->on_commit);
		/* Rollback won't happen after commit. */
		trigger_destroy(&txn->on_rollback);
	}
	txn_free_or_wakeup(txn);
	rmean_collect(rmean_box, IPROTO_COMMIT, 1);
}

/** Callback invoked when the transaction's journal write is finished. */
static void
txn_on_journal_write(struct journal_entry *entry)
{
	struct txn *txn = entry->complete_data;
	assert(txn->signature == TXN_SIGNATURE_UNKNOWN);
	txn->signature = entry->res;
	/*
	 * Some commit/rollback triggers require for in_txn fiber
	 * variable to be set so restore it for the time triggers
	 * are in progress.
	 */
	assert(in_txn() == NULL);
	fiber_set_txn(fiber(), txn);
	/*
	 * Use session and credentials of the original fiber for
	 * commit/rollback triggers.
	 */
	struct session *orig_session = fiber_get_session(fiber());
	struct session *session = (txn->fiber != NULL ?
				   fiber_get_session(txn->fiber) : NULL);
	if (session != NULL)
		fiber_set_session(fiber(), session);
	struct credentials *orig_creds = fiber_get_user(fiber());
	struct credentials *creds = (txn->fiber != NULL ?
				     fiber_get_user(txn->fiber) : NULL);
	if (creds != NULL)
		fiber_set_user(fiber(), creds);
	if (txn->signature < 0) {
		txn_complete_fail(txn);
		goto finish;
	}
	double stop_tm = ev_monotonic_now(loop());
	double delta = stop_tm - txn->start_tm;
	if (delta > too_long_threshold) {
		int n_rows = txn->n_new_rows + txn->n_applier_rows;
		say_warn_ratelimited("too long WAL write: %d rows at LSN %lld: "
				     "%.3f sec", n_rows,
				     (long long)(txn->signature - n_rows + 1),
				     delta);
	}
	if (txn_has_flag(txn, TXN_HAS_TRIGGERS))
		txn_run_wal_write_triggers(txn);
	if (!txn_has_flag(txn, TXN_WAIT_SYNC)) {
		txn_complete_success(txn);
	} else {
		int64_t lsn;
		uint32_t ack_origin_id;
		/*
		 * Synchro lsn is taken from the last global row of a
		 * transaction. When this is a remote transaction
		 * (n_applier_rows > 0) we know for sure the last applier row is
		 * the last global row. Otherwise we need to find the last
		 * global row.
		 */
		if (txn->n_applier_rows > 0) {
			ack_origin_id = instance_id;
			lsn = entry->rows[txn->n_applier_rows - 1]->lsn;
		} else {
			int i = entry->n_rows - 1;
			struct xrow_header **rows = entry->rows;
			if (!txn_is_fully_local(txn)) {
				while (rows[i]->group_id == GROUP_LOCAL)
					i--;
				assert(i >= 0);
				ack_origin_id = instance_id;
			} else {
				/*
				 * Fully local transactions use vclock[0]
				 * component and their WAL write confirms
				 * nothing. The code here uses ID nil as
				 * destination /dev/null for such acks.
				 */
				ack_origin_id = REPLICA_ID_NIL;
			}
			lsn = rows[i]->lsn;
		}
		txn_limbo_assign_lsn(&txn_limbo, ack_origin_id,
				     txn->limbo_entry, lsn);
		if (txn->fiber != NULL)
			fiber_wakeup(txn->fiber);
	}
finish:
	fiber_set_txn(fiber(), NULL);
	fiber_set_user(fiber(), orig_creds);
	fiber_set_session(fiber(), orig_session);
}

static struct journal_entry *
txn_journal_entry_new(struct txn *txn)
{
	struct journal_entry *req;
	struct txn_stmt *stmt;

	assert(txn->n_new_rows + txn->n_applier_rows > 0);

	struct region *txn_region = tx_region_acquire(txn);
	req = journal_entry_new(txn->n_new_rows + txn->n_applier_rows,
				txn_region, txn_on_journal_write, txn);
	tx_region_release(txn, TX_ALLOC_SYSTEM);
	txn_region = NULL;
	if (req == NULL)
		return NULL;

	struct xrow_header **remote_row = req->rows;
	struct xrow_header **local_row = req->rows + txn->n_applier_rows;
	bool is_sync = txn_has_flag(txn, TXN_WAIT_ACK);

	/*
	 * A transaction which consists of NOPs solely should pass through the
	 * limbo without waiting. Even when the limbo is not empty. This is
	 * because otherwise they might fail with the limbo being not owned by
	 * the NOPs owner. But it does not matter, because they just need to
	 * bump vclock. There is nothing to confirm or rollback in them.
	 */
	bool is_fully_nop = true;

	stailq_foreach_entry(stmt, &txn->stmts, next) {
		if (stmt->has_triggers) {
			txn_init_triggers(txn);
			rlist_splice(&txn->on_commit, &stmt->on_commit);
		}

		/* A read (e.g. select) request or
		 * a temporary's space metadata update.
		 */
		if (stmt->row == NULL)
			continue;

		if (stmt->row->type != IPROTO_NOP) {
			is_fully_nop = false;
			/*
			 * _truncate is the only space which can be synchronous
			 * and produce local rows at the same time (when
			 * truncation is done for a local space). Do not treat
			 * such row as synchronous.
			 */
			assert(stmt->row->group_id != GROUP_LOCAL ||
			       !space_is_sync(stmt->space) ||
			       space_id(stmt->space) == BOX_TRUNCATE_ID);
			is_sync = is_sync ||
				(replication_mode == REPLICATION_MODE_LEGACY &&
				 stmt->space != NULL &&
				 space_is_sync(stmt->space) &&
				 stmt->row->group_id != GROUP_LOCAL);
		}

		if (stmt->row->replica_id == 0)
			*local_row++ = stmt->row;
		else
			*remote_row++ = stmt->row;

		req->approx_len += xrow_approx_len(stmt->row);
	}
	if (!txn_has_flag(txn, TXN_FORCE_ASYNC) && !is_fully_nop) {
		if (txn_is_fully_local(txn)) {
			/*
			 * There is a check for all-local rows, because a fully
			 * local transaction can be made synchronous by user
			 * with `is_sync` (or `IPROTO_IS_SYNC`), that is
			 * prohibited. Though, such transaction should not
			 * become synchronous implicitly due to touching system
			 * spaces, since space cannot be local and synchronous
			 * at the same time.
			 */
			if (is_sync) {
				assert(txn_has_flag(txn, TXN_WAIT_ACK));
				diag_set(IllegalParams,
					 "An attempt to commit a fully local "
					 "transaction synchronously");
				return NULL;
			}
		} else if (replication_mode == REPLICATION_MODE_SYNC &&
			   txn->n_applier_rows == 0) {
			is_sync = true;
		}
		if (is_sync) {
			txn_set_flags(txn, TXN_WAIT_SYNC | TXN_WAIT_ACK);
		} else if (!txn_limbo_is_empty(&txn_limbo)) {
			/*
			 * There some sync entries on the
			 * fly thus wait for their completion
			 * even if this particular transaction
			 * doesn't touch sync space (each sync txn
			 * should be considered as a barrier).
			 */
			txn_set_flags(txn, TXN_WAIT_SYNC);
		}
	}

	assert(remote_row == req->rows + txn->n_applier_rows);
	assert(local_row == remote_row + txn->n_new_rows);

	static const uint8_t flags_map[] = {
		[TXN_WAIT_SYNC] = IPROTO_FLAG_WAIT_SYNC,
		[TXN_WAIT_ACK] = IPROTO_FLAG_WAIT_ACK,
	};

	req->flags |= flags_map[txn->flags & TXN_WAIT_SYNC];
	req->flags |= flags_map[txn->flags & TXN_WAIT_ACK];

	return req;
}

/** Defer cleanup until a yielding prepare callback has returned. */
static int
txn_prepare_on_yield(struct trigger *trigger, void *event)
{
	(void)event;
	struct txn *txn = trigger->data;
	txn->status = TXN_ABORTED;
	txn_set_flags(txn, TXN_IS_ABORTED_BY_YIELD);
	return 0;
}

/**
 * Run statement hooks in execution order before engine prepare assigns PSNs.
 */
static int
txn_run_prepare_triggers(struct txn *txn)
{
	struct trigger on_yield;
	trigger_create(&on_yield, txn_prepare_on_yield, txn, NULL);
	trigger_add(&fiber()->on_yield, &on_yield);
	struct txn_stmt *stmt;
	int rc = 0;
	stailq_foreach_entry(stmt, &txn->stmts, next) {
		if (!stmt->has_triggers)
			continue;
		rc = trigger_run_reverse(&stmt->on_prepare, stmt);
		if (rc == 0)
			rc = txn_check_can_continue(txn);
		if (rc != 0)
			break;
		trigger_destroy(&stmt->on_prepare);
	}
	trigger_clear(&on_yield);
	if (rc != 0) {
		txn->status = TXN_ABORTED;
		return -1;
	}
	return 0;
}

int
txn_prepare(struct txn *txn)
{
	if (txn_check_can_continue(txn) != 0)
		return -1;

	if (txn->rollback_timer != NULL) {
		ev_timer_stop(loop(), txn->rollback_timer);
		txn->rollback_timer = NULL;
	}

	if (txn_event_before_commit_run_triggers(txn) != 0) {
		txn->status = TXN_ABORTED;
		return -1;
	}
	/*
	 * Transaction can be aborted by a yield in the `before_commit' trigger.
	 */
	if (txn_check_can_continue(txn) != 0)
		return -1;

	if (txn_has_flag(txn, TXN_HAS_STMT_PREPARE_TRIGGERS) &&
	    txn_run_prepare_triggers(txn) != 0)
		return -1;

	assert(txn->psn == 0);
	/* psn must be set before calling engine handlers. */
	txn->psn = txn_next_psn++;

	/*
	 * Perform transaction conflict resolution.
	 */
	for (size_t i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
		if (txn->engines[i] != NULL &&
		    engine_prepare(txn->engines[i], txn) != 0) {
			txn->psn = 0;
			return -1;
		}
	}
	/*
	 * Non-memtx transactions can use memtx MVCC (for example, transactions
	 * reading from sysview), so we need to finalize prepare of all
	 * transactions, not only memtx ones.
	 */
	memtx_tx_prepare_finalize(txn);

	trigger_clear(&txn->fiber_on_stop);
	trigger_clear(&txn->fiber_on_yield);

	txn->start_tm = ev_monotonic_now(loop());
	txn->status = TXN_PREPARED;
	return 0;
}

/**
 * Complete transaction early if it is barely nop.
 */
static bool
txn_commit_nop(struct txn *txn)
{
	if (txn_is_nop(txn)) {
		/*
		 * A transcation without any new rows may still have
		 * on_commit triggers, for example if it's a ddl operation
		 * for a fully-temporary space.
		 */
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &txn->stmts, next) {
			if (stmt->has_triggers) {
				txn_init_triggers(txn);
				rlist_splice(&txn->on_commit, &stmt->on_commit);
			}
		}

		txn->signature = TXN_SIGNATURE_NOP;
		txn_complete_success(txn);
		fiber_set_txn(fiber(), NULL);
		return true;
	}

	return false;
}

/**
 * Try to place the transaction inside the synchronous transaction queue. This
 * must be done before the WAL write, because nothing should fail after the WAL
 * write completes.
 */
static int
txn_add_limbo_entry(struct txn *txn, const struct journal_entry *req,
		    enum txn_commit_wait_mode wait_mode)
{
	/*
	 * Remote rows, if any, come before local rows, so check for originating
	 * instance id in the first row.
	 */
	uint32_t origin_id = req->rows[0]->replica_id;
	if (origin_id == 0 && txn_limbo_would_block(&txn_limbo) &&
	    wait_mode == TXN_COMMIT_WAIT_MODE_NONE) {
		diag_set(ClientError, ER_SYNC_QUEUE_FULL);
		return -1;
	}
	return txn_limbo_submit(&txn_limbo, origin_id, txn, req->approx_len);
}

static int
txn_commit_impl(struct txn *txn, enum txn_commit_wait_mode wait_mode)
{
	struct journal_entry *req;
	txn->fiber = fiber();
	if (txn_prepare(txn) != 0)
		goto rollback_abort;
	if (txn_commit_nop(txn)) {
		txn_free(txn);
		return 0;
	}
	req = txn_journal_entry_new(txn);
	if (req == NULL)
		goto rollback_abort;
	if (wait_mode != TXN_COMMIT_WAIT_MODE_COMPLETE) {
		assert(wait_mode == TXN_COMMIT_WAIT_MODE_SUBMIT ||
		       wait_mode == TXN_COMMIT_WAIT_MODE_NONE);
		ERROR_INJECT(ERRINJ_TXN_COMMIT_ASYNC, {
			diag_set(ClientError, ER_INJECTION,
				 "txn commit async injection");
			goto rollback_abort;
		});
		if (wait_mode == TXN_COMMIT_WAIT_MODE_NONE &&
		    journal_queue_would_block()) {
			diag_set(ClientError, ER_WAL_QUEUE_FULL);
			goto rollback_abort;
		}
	}
	/*
	 * Do not cache the flag value in a variable. The flag might be deleted
	 * during WAL write. This can happen for async transactions created
	 * during CONFIRM write, whose all blocking sync transactions get
	 * confirmed. Then they turn the async transaction into just a plain
	 * txn not waiting for anything.
	 */
	if (txn_has_flag(txn, TXN_WAIT_SYNC) &&
	    txn_add_limbo_entry(txn, req, wait_mode) != 0) {
		goto rollback_abort;
	}
	fiber_set_txn(fiber(), NULL);
	if (journal_write_submit(req) != 0)
		goto rollback_io;
	if (wait_mode != TXN_COMMIT_WAIT_MODE_COMPLETE) {
		if (txn_has_flag(txn, TXN_IS_DONE))
			goto finish_done;
		txn->fiber = NULL;
		return 0;
	}
	while (!req->is_complete)
		fiber_yield();
	if (req->res < 0) {
		diag_set_journal_res(req->res);
		goto rollback_io;
	}
	if (txn_has_flag(txn, TXN_WAIT_SYNC)) {
		struct txn_limbo_entry *limbo_entry = txn->limbo_entry;
		assert(limbo_entry->lsn > 0);
		enum txn_limbo_wait_entry_result rc =
			txn_limbo_wait_complete(&txn_limbo, limbo_entry);
		if (rc == TXN_LIMBO_WAIT_ENTRY_SUCCESS)
			goto finish_done;
		if (rc == TXN_LIMBO_WAIT_ENTRY_FAIL_DETACH) {
			txn->fiber = NULL;
			return -1;
		}
		assert(rc == TXN_LIMBO_WAIT_ENTRY_FAIL_COMPLETE);
		goto rollback;
	}
finish_done:
	assert(txn_has_flag(txn, TXN_IS_DONE));
	assert(txn->signature >= 0);
	txn_free(txn);
	return 0;

rollback_io:
	diag_log();
rollback_abort:
	txn->signature = TXN_SIGNATURE_ABORT;
rollback:
	assert(txn->signature != TXN_SIGNATURE_UNKNOWN);
	assert(txn->fiber != NULL);
	if (!txn_has_flag(txn, TXN_IS_DONE)) {
		fiber_set_txn(fiber(), txn);
		txn_rollback(txn);
	} else {
		assert(in_txn() == NULL);
	}
	txn_free(txn);
	return -1;
}

int
txn_commit_submit(struct txn *txn)
{
	return txn_commit_impl(txn, TXN_COMMIT_WAIT_MODE_SUBMIT);
}

int
txn_commit(struct txn *txn)
{
	return txn_commit_impl(txn, TXN_COMMIT_WAIT_MODE_COMPLETE);
}

void
txn_rollback_stmt(struct txn *txn)
{
	if (txn == NULL || txn->in_sub_stmt == 0)
		return;
	assert(txn->in_sub_stmt > 0);
	txn->in_sub_stmt--;
	txn_rollback_to_svp(txn, txn->sub_stmt_begin[txn->in_sub_stmt], false);
}

void
txn_rollback(struct txn *txn)
{
	assert(txn == in_txn());
	assert(txn->signature != TXN_SIGNATURE_UNKNOWN);
	txn->status = TXN_ABORTED;
	trigger_clear(&txn->fiber_on_stop);
	trigger_clear(&txn->fiber_on_yield);
	txn_complete_fail(txn);
	fiber_set_txn(fiber(), NULL);
}

void
txn_abort(struct txn *txn)
{
	assert(!diag_is_empty(diag_get()));
	assert(txn->signature == TXN_SIGNATURE_UNKNOWN);
	txn->signature = TXN_SIGNATURE_ABORT;
	txn_rollback(txn);
}

bool
txn_read_view_is_valid(int64_t psn)
{
	return psn >= txn_schema_psn;
}

void
txn_invalidate_read_views(struct txn *except)
{
	txn_schema_psn = txn_next_psn;
	struct txn *txn;
	rlist_foreach_entry(txn, &txns, in_txns) {
		if (txn != except && txn_has_flag(txn, TXN_SUPPORTS_MVCC) &&
		    (txn->status == TXN_INPROGRESS ||
		     txn->status == TXN_IN_READ_VIEW))
			txn_abort_with_conflict(txn);
	}
}

void
txn_send_to_read_view(struct txn *txn, int64_t psn)
{
	assert(psn >= TXN_MIN_PSN);
	if (txn->status == TXN_ABORTED)
		return;
	assert(txn->status == TXN_INPROGRESS ||
	       txn->status == TXN_IN_READ_VIEW);
	assert(txn_has_flag(txn, TXN_SUPPORTS_MVCC));
	if (!txn_read_view_is_valid(psn)) {
		txn_abort_with_conflict(txn);
		return;
	}
	if (!stailq_empty(&txn->stmts)) {
		/*
		 * If a transaction intends to write, abort it now because it
		 * won't be able to commit once sent to a read view anyway.
		 */
		assert(txn->status == TXN_INPROGRESS);
		txn_abort_with_conflict(txn);
		return;
	}
	for (int i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
		struct engine *engine = engines[i];
		if (engine->flags & ENGINE_SUPPORTS_MVCC) {
			/*
			 * We must create a read view in all engines that
			 * support MVCC, even those that haven't been used in
			 * this transaction so far, because they may be enabled
			 * in future statements. To do that, we need to start
			 * this transaction in those engines first.
			 */
			VERIFY(txn_begin_in_engine(engine, txn) == 0);
			engine_send_to_read_view(engine, txn, psn);
		} else {
			assert(txn->engines[i] == NULL);
		}
	}
	txn->status = TXN_IN_READ_VIEW;
}

void
txn_abort_with_conflict(struct txn *txn)
{
	if (txn->status == TXN_ABORTED)
		return;
	assert(txn->status == TXN_INPROGRESS ||
	       txn->status == TXN_IN_READ_VIEW);
	assert(txn_has_flag(txn, TXN_SUPPORTS_MVCC));
	for (int i = 0; i < MAX_TX_ENGINE_COUNT; i++) {
		struct engine *engine = txn->engines[i];
		if (engine != NULL &&
		    (engine->flags & ENGINE_SUPPORTS_MVCC))
			engine_abort_with_conflict(engine, txn);
	}
	txn->status = TXN_ABORTED;
	txn_set_flags(txn, TXN_IS_CONFLICTED);
}

int
txn_check_singlestatement(struct txn *txn, const char *where)
{
	if (!txn_is_first_statement(txn)) {
		diag_set(ClientError, ER_MULTISTATEMENT_TRANSACTION, where);
		return -1;
	}
	return 0;
}

bool
txn_can_yield(struct txn *txn, bool set)
{
	assert(txn == in_txn());
	bool could = txn_has_flag(txn, TXN_CAN_YIELD);
	if (set) {
		txn_set_flags(txn, TXN_CAN_YIELD);
	} else {
		txn_clear_flags(txn, TXN_CAN_YIELD);
	}
	return could;
}

int64_t
box_txn_id(void)
{
	struct txn *txn = in_txn();
	if (txn != NULL)
		return txn->id;
	else
		return -1;
}

int
box_txn_isolation(void)
{
	struct txn *txn = in_txn();
	if (txn != NULL)
		return txn->isolation;
	else
		return -1;
}

bool
box_txn(void)
{
	return in_txn() != NULL;
}

int
box_txn_begin(void)
{
	if (in_txn()) {
		diag_set(ClientError, ER_ACTIVE_TRANSACTION);
		return -1;
	}
	if (txn_begin() == NULL)
		return -1;
	txn_set_timeout(in_txn(), txn_timeout_default);
	return 0;
}

int
box_txn_commit_ex(enum txn_commit_wait_mode wait_mode)
{
	struct txn *txn = in_txn();
	/**
	 * COMMIT is like BEGIN or ROLLBACK
	 * a "transaction-initiating statement".
	 * Do nothing if transaction is not started,
	 * it's the same as BEGIN + COMMIT.
	*/
	if (! txn)
		return 0;
	if (txn->in_sub_stmt) {
		diag_set(ClientError, ER_COMMIT_IN_SUB_STMT);
		return -1;
	}
	if (txn_check_can_complete(txn) != 0)
		return -1;
	return txn_commit_impl(txn, wait_mode);
}

int
box_txn_commit(void)
{
	return box_txn_commit_ex(TXN_COMMIT_WAIT_MODE_COMPLETE);
}

int
box_txn_rollback(void)
{
	struct txn *txn = in_txn();
	if (txn == NULL)
		return 0;
	if (txn->in_sub_stmt) {
		diag_set(ClientError, ER_ROLLBACK_IN_SUB_STMT);
		return -1;
	}
	if (txn_check_can_complete(txn) != 0)
		return -1;
	assert(txn->signature == TXN_SIGNATURE_UNKNOWN);
	txn->signature = TXN_SIGNATURE_ROLLBACK;
	txn_rollback(txn); /* doesn't throw */
	return 0;
}

void *
box_txn_alloc(size_t size)
{
	struct txn *txn = in_txn();
	if (txn == NULL) {
		/* There are no transaction yet - return an error. */
		diag_set(ClientError, ER_NO_TRANSACTION);
		return NULL;
	}
	union natural_align {
		void *p;
		double lf;
		long l;
	};
	return tx_region_aligned_alloc(txn, size, alignof(union natural_align),
				       TX_ALLOC_USER_DATA);
}

int
box_txn_set_timeout(double timeout)
{
	if (timeout <= 0) {
		diag_set(IllegalParams,
			 "timeout must be a number greater than 0");
		return -1;
	}
	struct txn *txn = in_txn();
	if (txn == NULL) {
		diag_set(ClientError, ER_NO_TRANSACTION);
		return -1;
	}
	if (txn->rollback_timer != NULL) {
		diag_set(ClientError, ER_ACTIVE_TIMER);
		return -1;
	}
	txn_set_timeout(txn, timeout);
	return 0;
}

void
box_txn_make_sync(void)
{
	if (replication_mode_enabled) {
		struct txn *txn = in_txn();
		if (txn != NULL) {
			txn->status = TXN_ABORTED;
			txn_set_flags(txn, TXN_IS_ABORTED_BY_DEPRECATED_API);
		}
		return;
	}
	txn_set_xrow_flags(IPROTO_FLAG_WAIT_ACK);
}

void
txn_set_xrow_flags(uint8_t xrow_flags)
{
	struct txn *txn = in_txn();
	/*
	 * Do nothing if transaction is not started,
	 * it's the same as BEGIN + COMMIT.
	 */
	if (!txn)
		return;

	const uint8_t flags_map[] = {
		[IPROTO_FLAG_WAIT_SYNC] = TXN_WAIT_SYNC,
		[IPROTO_FLAG_WAIT_ACK] = TXN_WAIT_ACK,
	};

	txn->flags |= flags_map[xrow_flags & IPROTO_FLAG_WAIT_SYNC];
	txn->flags |= flags_map[xrow_flags & IPROTO_FLAG_WAIT_ACK];
}

/** Wait for a linearization point for a transaction. */
static int
txn_make_linearizable(struct txn *txn)
{
	if (!memtx_tx_manager_use_mvcc_engine) {
		diag_set(ClientError, ER_UNSUPPORTED, "Linearizable "
			 "transaction", "disabled memtx mvcc engine");
		return -1;
	}
	return box_wait_linearization_point(txn->timeout);
}

int
txn_check_space_linearizability(const struct txn *txn,
				const struct space *space)
{
	assert(txn->isolation == TXN_ISOLATION_LINEARIZABLE);
	(void)txn;
	/* TODO (gh-7699): Enable linearizable transactions in Vinyl. */
	if (!space_is_memtx(space)) {
		diag_set(ClientError, ER_UNSUPPORTED,
			 tt_sprintf("space \"%s\"", space_name(space)),
			 "linearizable operations");
		return -1;
	}
	/*
	 * We can't guarantee linearizable access to async spaces. This would
	 * require checking whether **any** node in the replicaset has
	 * committed something, which's impossible as soon as at least one node
	 * becomes unavailable.
	 * The only exception are local and data-temporary spaces, which only
	 * store updates present on this particular node.
	 */
	bool is_sync = replication_mode == REPLICATION_MODE_LEGACY ?
		space_is_sync(space) :
		replication_mode == REPLICATION_MODE_SYNC;
	if (!is_sync && !space_is_data_temporary(space) &&
	    !space_is_local(space)) {
		diag_set(ClientError, ER_UNSUPPORTED,
			 tt_sprintf("space \"%s\"", space_name(space)),
			 "linearizable operations");
		return -1;
	}
	return 0;
}

int
box_txn_set_isolation(uint32_t level)
{
	if (level >= txn_isolation_level_MAX) {
		diag_set(IllegalParams, "unknown isolation level");
		return -1;
	}
	struct txn *txn = in_txn();
	if (txn == NULL) {
		diag_set(ClientError, ER_NO_TRANSACTION);
		return -1;
	}
	if (!stailq_empty(&txn->stmts)) {
		diag_set(ClientError, ER_ACTIVE_TRANSACTION);
		return -1;
	}
	if (level == TXN_ISOLATION_DEFAULT)
		level = txn_default_isolation;
	txn->isolation = level;
	if (level == TXN_ISOLATION_LINEARIZABLE)
		return txn_make_linearizable(txn);
	return 0;
}

struct txn_savepoint *
txn_savepoint_new(struct txn *txn, const char *name)
{
	assert(txn == in_txn());
	int name_len = name != NULL ? strlen(name) : 0;
	struct txn_savepoint *svp;
	static_assert(sizeof(svp->name) == 1,
		      "name member already has 1 byte for 0 termination");
	size_t size = sizeof(*svp) + name_len;
	svp = tx_region_aligned_alloc(txn, size, alignof(*svp),
				      TX_ALLOC_SYSTEM);
	if (svp == NULL) {
		diag_set(OutOfMemory, size, "region_aligned_alloc", "svp");
		return NULL;
	}
	svp->stmt = stailq_last(&txn->stmts);
	svp->in_sub_stmt = txn->in_sub_stmt;
	if (name != NULL) {
		/*
		 * If savepoint with given name already exists,
		 * erase it from the list. This has to be done
		 * in accordance with ANSI SQL compliance.
		 */
		struct txn_savepoint *old_svp =
			txn_savepoint_by_name(txn, name);
		if (old_svp != NULL)
			rlist_del(&old_svp->link);
		memcpy(svp->name, name, name_len + 1);
	} else {
		svp->name[0] = 0;
	}
	rlist_add_entry(&txn->savepoints, svp, link);
	return svp;
}

struct txn_savepoint *
txn_savepoint_by_name(struct txn *txn, const char *name)
{
	assert(txn == in_txn());
	struct txn_savepoint *sv;
	rlist_foreach_entry(sv, &txn->savepoints, link) {
		if (strcmp(sv->name, name) == 0)
			return sv;
	}
	return NULL;
}

box_txn_savepoint_t *
box_txn_savepoint(void)
{
	struct txn *txn = in_txn();
	if (txn == NULL) {
		diag_set(ClientError, ER_NO_TRANSACTION);
		return NULL;
	}
	/*
	 * Creating a savepoint does not create any statements in
	 * the transaction, so check if the transaction can be completed
	 * is sufficient.
	 */
	if (txn_check_can_complete(txn) != 0)
		return NULL;
	return txn_savepoint_new(txn, NULL);
}

int
box_txn_rollback_to_savepoint(box_txn_savepoint_t *svp)
{
	struct txn *txn = in_txn();
	if (txn == NULL) {
		diag_set(ClientError, ER_NO_TRANSACTION);
		return -1;
	}
	struct txn_stmt *stmt = svp->stmt == NULL ? NULL :
			stailq_entry(svp->stmt, struct txn_stmt, next);
	if (stmt != NULL && stmt->space == NULL && stmt->row == NULL) {
		/*
		 * The statement at which this savepoint was
		 * created has been rolled back.
		 */
		diag_set(ClientError, ER_NO_SUCH_SAVEPOINT);
		return -1;
	}
	if (svp->in_sub_stmt != txn->in_sub_stmt) {
		diag_set(ClientError, ER_NO_SUCH_SAVEPOINT);
		return -1;
	}
	/*
	 * Rollback to savepoint does not create any statements in
	 * the transaction, so check if the transaction can be completed
	 * is sufficient.
	 */
	if (txn_check_can_complete(txn) != 0)
		return -1;
	txn_rollback_to_svp(txn, svp->stmt, true);
	/* Discard from list all newer savepoints. */
	RLIST_HEAD(discard);
	rlist_cut_before(&discard, &txn->savepoints, &svp->link);
	return 0;
}

void
txn_savepoint_release(struct txn_savepoint *svp)
{
	struct txn *txn = in_txn();
	assert(txn != NULL);
	/* Make sure that savepoint hasn't been released yet. */
	struct txn_stmt *stmt = svp->stmt == NULL ? NULL :
				stailq_entry(svp->stmt, struct txn_stmt, next);
	assert(stmt == NULL || (stmt->space != NULL && stmt->row != NULL));
	(void) stmt;
	/*
	 * Discard current savepoint alongside with all
	 * created after it savepoints.
	 */
	RLIST_HEAD(discard);
	rlist_cut_before(&discard, &txn->savepoints, rlist_next(&svp->link));
}

static int
txn_on_stop(struct trigger *trigger, void *event)
{
	(void) trigger;
	(void) event;
	struct txn *txn = in_txn();
	assert(txn->signature == TXN_SIGNATURE_UNKNOWN);
	txn->signature = TXN_SIGNATURE_ROLLBACK;
	txn_rollback(txn);
	return 0;
}

/**
 * Transaction rollback timer callback.
 *
 * As opposed to abort-by-yield, it is OK to postpone the rollback, because in
 * memtx the transaction can be aborted by timeout only when MVCC is on.
 * Moreover, rolling back the transaction here would actually be harmful for
 * vinyl because it could delete the statement executed at this very moment
 * if it yielded for too long while reading disk.
 */
static void
txn_on_timeout(ev_loop *loop, ev_timer *watcher, int revents)
{
	(void) loop;
	(void) revents;
	struct txn *txn = (struct txn *)watcher->data;
	txn->status = TXN_ABORTED;
	txn_set_flags(txn, TXN_IS_ABORTED_BY_TIMEOUT);
}

/**
 * Memtx yield-in-transaction trigger callback.
 *
 * In case of a yield inside memtx multi-statement transaction
 * we must, first of all, roll back the effects of the transaction
 * so that concurrent transactions won't see dirty, uncommitted
 * data.
 *
 * Second, we must abort the transaction, since it has been rolled
 * back implicitly. The transaction can not be rolled back
 * completely from within a yield trigger, since a yield trigger
 * can't fail. Instead, we mark the transaction as aborted and
 * raise an error on attempt to commit it.
 *
 * So much hassle to be user-friendly until we have a true
 * interactive transaction support in memtx.
 */
static int
txn_on_yield(struct trigger *trigger, void *event)
{
	(void) trigger;
	(void) event;
	struct txn *txn = in_txn();
	assert(txn != NULL);
	if (txn->status != TXN_ABORTED && !txn_has_flag(txn, TXN_CAN_YIELD)) {
		txn_rollback_to_svp(txn, NULL, true);
		txn->status = TXN_ABORTED;
		txn_set_flags(txn, TXN_IS_ABORTED_BY_YIELD);
		say_warn("Transaction has been aborted by a fiber yield");
		if (txn_has_flag(txn, TXN_HAS_TRIGGERS)) {
			/* Can't rollback more than once. */
			trigger_destroy(&txn->on_rollback);
			/* Commit won't happen after rollback. */
			trigger_destroy(&txn->on_commit);
		}
		return 0;
	}
	if (txn->rollback_timer == NULL && txn->timeout != TIMEOUT_INFINITY) {
		size_t size;
		txn->rollback_timer =
			tx_region_alloc_object(txn, TX_OBJECT_EV_TIMER, &size);
		if (txn->rollback_timer == NULL)
			panic("Out of memory on creation of rollback timer");
		ev_timer_init(txn->rollback_timer, txn_on_timeout,
			      txn->timeout, 0);
		txn->rollback_timer->data = txn;
		ev_timer_start(loop(), txn->rollback_timer);
	}
	return 0;
}

struct txn *
txn_detach(void)
{
	struct txn *txn = in_txn();
	if (txn == NULL)
		return NULL;
	txn_on_yield(NULL, NULL);
	trigger_clear(&txn->fiber_on_yield);
	trigger_clear(&txn->fiber_on_stop);
	fiber_set_txn(fiber(), NULL);
	return txn;
}

void
txn_attach(struct txn *txn)
{
	assert(txn != NULL);
	assert(!in_txn());
	fiber_set_txn(fiber(), txn);
	trigger_add(&fiber()->on_yield, &txn->fiber_on_yield);
	trigger_add(&fiber()->on_stop, &txn->fiber_on_stop);
}

void
txn_stmt_mark_as_temporary(struct txn_stmt *stmt)
{
	assert(stmt->row != NULL);
	/* Revert row counter increases. */
	txn_update_row_counts(stmt->txn, stmt, -1);
	stmt->row = NULL;
}
