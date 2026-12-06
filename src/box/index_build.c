#define RB_CMP_TREE_ARG
#include "index_build.h"

#include "box.h"
#include "errinj.h"
#include "fiber_cond.h"
#include "schema.h"
#include "session.h"
#include "trigger.h"
#include "tuple.h"
#include "txn.h"
#include "small/region.h"
#define RB_COMPACT 1
#include "small/rb.h"

struct index_build_ctx;
struct index_build_row;
struct index_build_own_key;
struct index_build_deleted;

/** Effect of own changes on the owner of a secondary key. */
struct index_build_own_state {
	/** Own insertion made the result independent of the physical index. */
	bool has_insert;
	/** Current own owner, or NULL after deleting it. */
	struct tuple *owner;
};

/** One ordered change of a unique secondary key. */
struct index_build_log_entry {
	/** Membership in the owning row. */
	struct rlist in_row;
	/** Indexed own changes sharing this secondary key. */
	struct index_build_own_key *own_key;
	/** State before this operation, restored by suffix rollback. */
	struct index_build_own_state previous;
	/**
	 * The tuple deleted by this operation, identified by its primary key.
	 * NULL for INSERTs and DELETEs following an own INSERT of this key.
	 */
	struct index_build_deleted *deleted;
	/** Whether this operation removes its owner. */
	bool is_delete;
};

/** A write_set entry for one secondary key inserted by a transaction. */
struct index_build_write {
	/** Membership in the build's conflict tree. */
	rb_node(struct index_build_write) in_tree;
	/** Transaction inserting the key. */
	struct txn *txn;
	/** Key parts owned by the transaction's own-key state. */
	const char *key;
	/** INSERT log entries sharing the write_set entry across statements. */
	unsigned refs;
};

/** write_set entries for all transactions participating in the build. */
struct index_build_write_set {
	/** Root maintained by the intrusive red-black tree implementation. */
	struct index_build_write *rbt_root;
	/** Definition of the secondary keys stored in the tree. */
	struct key_def *key_def;
};

/**
 * A primary-key owner removed by one or more own DELETE log entries.
 *
 * For a multikey index over the elements of the second field, deleting
 * {1, {'a', 'a', 'b'}} produces two DELETE log entries for secondary key 'a'
 * and primary key 1. Both refer to the same object, so refs is 2.
 * The object is kept until both log entries are released.
 */
struct index_build_deleted {
	/** Membership in the secondary key's deleted-owner set. */
	rb_node(struct index_build_deleted) in_tree;
	/** Referenced tuple supplying the primary key. */
	struct tuple *tuple;
	/** DELETE log entries retaining this owner. */
	unsigned refs;
};

/**
 * Primary-key owners removed by this transaction before its first own INSERT
 * of the secondary key.
 *
 * For example, while building a unique index on the second field:
 *
 *     s:delete{1} -- removes {1, 'a'}
 *     s:delete{2} -- removes {2, 'a'}
 *
 *     own_key: 'a'
 *         deleted:
 *             PK = 1
 *             PK = 2
 *
 * Source tuples can still share this secondary key because the unique index
 * is not built yet. When checking uniqueness, a lookup result whose PK is in
 * this set is treated as deleted by this transaction.
 */
struct index_build_deleted_set {
	/** Root maintained by the intrusive red-black tree implementation. */
	struct index_build_deleted *rbt_root;
	/** Primary-key definition used to compare owners. */
	struct key_def *key_def;
};

/** Indexed own changes of one secondary key in one build. */
struct index_build_own_key {
	/** Membership in the transaction's own-key set. */
	rb_node(struct index_build_own_key) in_tree;
	/** Build defining this secondary key. */
	struct index_build_ctx *ctx;
	/** Key parts copied into the allocation after this struct. */
	const char *key;
	/** Log entries retaining this key and its overlay. */
	unsigned refs;
	/** write_set entry kept while this key has live INSERT log entries. */
	struct index_build_write *write;
	/** Current result of the transaction's own changes. */
	struct index_build_own_state state;
	/**
	 * Primary-key owners removed before the first own INSERT of this key.
	 * Until that INSERT, uniqueness checks read the physical index and
	 * use this set to ignore tuples already deleted by this transaction.
	 *
	 * After an own INSERT, state.owner records the tuple holding the key.
	 * Deleting that tuple clears it. Subsequent operations use this state
	 * without looking up the physical index or adding to this set.
	 * Earlier deletions remain here because rollback to a point before
	 * that INSERT may need them again when checking the physical index.
	 */
	struct index_build_deleted_set deleted;
};

/** Own-key state indexed separately from write_set entries. */
struct index_build_own_key_set {
	/** Root maintained by the intrusive red-black tree implementation. */
	struct index_build_own_key *rbt_root;
};

/**
 * A row read by the main loop or changed by a concurrent statement.
 * Holds references to its old and new tuples until commit or rollback.
 */
struct index_build_row {
	/** Membership in the statement or batch. */
	struct rlist link;
	/**
	 * Key changes made by this row, in execution order.
	 * REPLACE logs DELETEs for the old tuple's keys, then INSERTs for
	 * the new tuple's keys. A multikey tuple can produce several keys,
	 * each logged separately. Entries are kept until row cleanup.
	 */
	struct rlist log;
	/** Build owning the row. */
	struct index_build_ctx *ctx;
	/** Source transaction, owning the statement or batch callbacks. */
	struct txn *txn;
	/** Source tuple before replacement, referenced. */
	struct tuple *old_tuple;
	/** Source tuple after replacement, referenced. */
	struct tuple *new_tuple;
	/** Engine-owned resources and undo state, NULL if none are needed. */
	void *state;
	/** Whether the row belongs to the scan. */
	bool is_main;
	/** Whether insert_main or replace_concurrent completed successfully. */
	bool is_applied;
};

/**
 * Callbacks for one source statement and the rows changed by it.
 * A statement such as DELETE_RANGE may change several rows.
 */
struct index_build_stmt {
	/** Membership in the build, for detaching callbacks at completion. */
	struct rlist link;
	/** Rows in original execution order. */
	struct rlist rows;
	/** Build context, valid until the callbacks are detached. */
	struct index_build_ctx *ctx;
	/** Original source statement, including its engine savepoint. */
	struct txn_stmt *stmt;
	/** Prepare callback. */
	struct trigger on_prepare;
	/** Commit callback. */
	struct trigger on_commit;
	/** Rollback callback. */
	struct trigger on_rollback;
};

/** One scan transaction, including partial prepare cleanup. */
struct index_build_batch {
	/** Build context. */
	struct index_build_ctx *ctx;
	/** Builder waiting for completion, including a detached commit. */
	struct fiber *fiber;
	/** Rows in primary-key order. */
	struct rlist rows;
	/** Previous prepared prefix, owned here after cursor advancement. */
	struct tuple *old_cursor;
	/** Whether prepare advanced the cursor. */
	bool advanced;
	/** The terminal callback has released all batch resources. */
	bool is_done;
};

/** State spanning the scan and concurrent source transactions. */
struct index_build_ctx {
	/** Hidden destination index. */
	struct index *index;
	/** Format enforced by the build. */
	struct tuple_format *format;
	/** Engine callbacks. */
	const struct index_build_vtab *vtab;
	/** Primary-key comparison definition. */
	struct key_def *pk_def;
	/** Last tuple of the prepared prefix, referenced. */
	struct tuple *cursor;
	/** Last tuple read by the active batch, owned by its row. */
	struct tuple *batch_cursor;
	/** write_set entries used only to find uniqueness conflicts. */
	struct index_build_write_set write_set;
	/** Attached concurrent statement callbacks. */
	struct rlist stmts;
	/**
	 * Number of on_replace callbacks still collecting and checking rows.
	 *
	 * A callback can yield while reserving Vinyl memory quota or reading
	 * from disk to check uniqueness. Several fibers can therefore have
	 * unfinished callbacks at the same time.
	 *
	 * For example, a writer enters on_replace and waits for quota while
	 * holding pointers to this context and its captured rows. Meanwhile,
	 * the builder finishes or fails. If it frees the rows and returns,
	 * the writer will access invalid objects when it resumes.
	 *
	 * A callback decrements the counter when it finishes collecting and
	 * checking rows, even if its transaction is still open. The remaining
	 * prepare, commit and rollback callbacks are tracked through stmts.
	 * A zero counter therefore does not mean all writers have prepared.
	 *
	 * Cleanup first sets draining to reject new writes and aborts attached
	 * MVCC transactions that have not prepared yet. They can no longer
	 * commit, so removing their prepare callbacks cannot lose a successful
	 * write. Prepared transactions have already run their prepare
	 * callbacks. Rows skipped to the right of the cursor are handled by
	 * the main scan. Online Memtx writers without MVCC cannot yield before
	 * prepare without being rolled back by their on_yield handler.
	 *
	 * Aborting a transaction does not stop an on_replace callback already
	 * running in its fiber: it must still resume and return. Cleanup waits
	 * for this counter to reach zero before detaching the remaining
	 * statement callbacks and releasing the rows and context. The last
	 * on_replace callback to finish signals checks_done.
	 */
	unsigned active_checks;
	/** Reject new writes while waiting for active checks at completion. */
	bool draining;
	/** Woken when the last yielding check returns. */
	struct fiber_cond checks_done;
	/** Source-space trigger. */
	struct trigger on_replace;
	/** Source space identifier for the local progress marker. */
	uint32_t space_id;
	/** Whether uniqueness checks are needed. */
	bool check_unique;
	/** A concurrent write changed the in-progress scan prefix. */
	bool restart;
	/** EOF was read. All subsequent writes belong to the built prefix. */
	bool scan_done;
	/** A rollback could not restore the hidden index. */
	struct diag diag;
};

/**
 * Order transaction-local key states by build and then secondary key.
 * Changes to different indexes must have independent state even when their
 * keys compare equal.
 */
static int
index_build_own_key_compare(const struct index_build_own_key_set *set,
			    const struct index_build_own_key *a,
			    const struct index_build_own_key *b)
{
	(void)set;
	if (a->ctx != b->ctx)
		return ((uintptr_t)a->ctx > (uintptr_t)b->ctx) -
		       ((uintptr_t)a->ctx < (uintptr_t)b->ctx);
	struct key_def *def = a->ctx->index->def->key_def;
	return key_compare(a->key, def->part_count, HINT_NONE,
			   b->key, def->part_count, HINT_NONE, def);
}

rb_gen(MAYBE_UNUSED static inline, index_build_own_key_set_,
       struct index_build_own_key_set, struct index_build_own_key, in_tree,
       index_build_own_key_compare);

static int
index_build_deleted_compare(const struct index_build_deleted_set *set,
			    const struct index_build_deleted *a,
			    const struct index_build_deleted *b)
{
	return tuple_compare(a->tuple, HINT_NONE, b->tuple, HINT_NONE,
			     set->key_def);
}

rb_gen(MAYBE_UNUSED static inline, index_build_deleted_set_,
       struct index_build_deleted_set, struct index_build_deleted, in_tree,
       index_build_deleted_compare);

/**
 * Order write_set entries by secondary key and then transaction.
 * This groups writers of the same key while retaining a separate entry
 * for each transaction.
 */
static int
index_build_write_compare(const struct index_build_write_set *set,
			  const struct index_build_write *a,
			  const struct index_build_write *b)
{
	struct key_def *def = set->key_def;
	int rc = key_compare(a->key, def->part_count, HINT_NONE,
			     b->key, def->part_count, HINT_NONE, def);
	return rc != 0 ? rc : ((uintptr_t)a->txn > (uintptr_t)b->txn) -
			     ((uintptr_t)a->txn < (uintptr_t)b->txn);
}

rb_gen(MAYBE_UNUSED static inline, index_build_write_set_,
       struct index_build_write_set, struct index_build_write, in_tree,
       index_build_write_compare);

/**
 * The builder must capture every tuple changed by a statement, using the
 * tuple objects stored in the source indexes. stmt->old_tuple/new_tuple
 * are not sufficient for every engine: Memtx DELETE_RANGE can delete
 * several tuples, and Memtx may store compressed tuples that differ from
 * the tuples exposed through txn_stmt.
 *
 * iter_stmt lets the engine supply each old/new tuple pair. For example,
 * deleting two tuples produces two (old_tuple, NULL) callbacks. The build
 * code captures each pair as a separate row.
 *
 * This iteration is over tuples. Multikey and functional keys are
 * enumerated separately by index_build_capture_row(): inserting
 * {1, {'a', 'b'}} yields one (NULL, new_tuple) callback here, even if
 * the secondary index contains separate entries for 'a' and 'b'.
 *
 * The generic implementation handles a single pair from txn_stmt.
 */
int
generic_index_build_iter_stmt(struct txn_stmt *stmt,
			      index_build_stmt_iter_f cb, void *arg)
{
	return cb(stmt->old_tuple, stmt->new_tuple, arg);
}

/**
 * Find or create this transaction's state for a secondary key in this build.
 * Return a reference for a log entry. Entries for the same key share its
 * owned copy and uniqueness-check state.
 */
static struct index_build_own_key *
index_build_own_key_ref(struct index_build_row *row, const char *key,
			uint32_t key_size)
{
	struct index_build_own_key_set *set = row->txn->index_build_keys;
	if (set == NULL) {
		set = xmalloc(sizeof(*set));
		index_build_own_key_set_new(set);
		row->txn->index_build_keys = set;
	}
	struct index_build_own_key probe = {.ctx = row->ctx, .key = key};
	struct index_build_own_key *own_key =
		index_build_own_key_set_search(set, &probe);
	if (own_key == NULL) {
		own_key = xcalloc(1, sizeof(*own_key) + key_size);
		own_key->ctx = row->ctx;
		char *data = (char *)(own_key + 1);
		memcpy(data, key, key_size);
		own_key->key = data;
		index_build_deleted_set_new(&own_key->deleted);
		own_key->deleted.key_def = row->ctx->pk_def;
		index_build_own_key_set_insert(set, own_key);
	}
	own_key->refs++;
	return own_key;
}

/**
 * Free the own-key state and its key when no log entries reference it.
 * The write_set entry borrowing the key must already have been removed.
 */
static void
index_build_own_key_unref(struct index_build_row *row,
			  struct index_build_own_key *own_key)
{
	if (--own_key->refs != 0)
		return;
	assert(own_key->write == NULL);
	assert(index_build_deleted_set_empty(&own_key->deleted));
	struct index_build_own_key_set *set = row->txn->index_build_keys;
	assert(set != NULL);
	index_build_own_key_set_remove(set, own_key);
	free(own_key);
	if (index_build_own_key_set_empty(set)) {
		row->txn->index_build_keys = NULL;
		free(set);
	}
}

/**
 * Record a primary-key owner deleted before the first own INSERT of this
 * secondary key. DELETE log entries for the same owner share this record.
 * Its tuple stays referenced until the last of those entries is released.
 */
static struct index_build_deleted *
index_build_deleted_ref(struct index_build_own_key *own_key,
			struct tuple *tuple)
{
	struct index_build_deleted probe = {.tuple = tuple};
	struct index_build_deleted *deleted =
		index_build_deleted_set_search(&own_key->deleted, &probe);
	if (deleted == NULL) {
		deleted = xmalloc(sizeof(*deleted));
		deleted->tuple = tuple;
		tuple_ref(tuple);
		deleted->refs = 0;
		index_build_deleted_set_insert(&own_key->deleted, deleted);
	}
	deleted->refs++;
	return deleted;
}

/**
 * Release one DELETE log entry's reference to the deleted tuple record.
 * Keep the record and its tuple alive while other log entries refer to it.
 */
static void
index_build_deleted_unref(struct index_build_own_key *own_key,
			  struct index_build_deleted *deleted)
{
	if (--deleted->refs == 0) {
		index_build_deleted_set_remove(&own_key->deleted, deleted);
		tuple_unref(deleted->tuple);
		free(deleted);
	}
}

/**
 * Register this transaction as a writer of the secondary key for conflict
 * checks. Its INSERT log entries share one write_set entry and keep it
 * registered until all of them have been released.
 */
static void
index_build_write_ref(struct index_build_own_key *own_key, struct txn *txn)
{
	struct index_build_write *write = own_key->write;
	if (write == NULL) {
		write = xmalloc(sizeof(*write));
		write->txn = txn;
		write->key = own_key->key;
		write->refs = 0;
		index_build_write_set_insert(&own_key->ctx->write_set, write);
		own_key->write = write;
	}
	write->refs++;
}

/** Remove the write_set entry when its last INSERT log entry is released. */
static void
index_build_write_unref(struct index_build_own_key *own_key)
{
	struct index_build_write *write = own_key->write;
	assert(write != NULL && write->refs > 0);
	if (--write->refs != 0)
		return;
	index_build_write_set_remove(&own_key->ctx->write_set, write);
	free(write);
	own_key->write = NULL;
}

/**
 * Remove the row's operations from uniqueness and conflict tracking.
 * On rollback, also undo their effect on the transaction's own-key state.
 */
static void
index_build_untrack(struct index_build_row *row, bool rollback)
{
	struct index_build_log_entry *entry, *next;
	rlist_foreach_entry_safe_reverse(entry, &row->log, in_row, next) {
		struct index_build_own_key *own_key = entry->own_key;
		/* Commit can release statements in their original order. */
		if (rollback)
			own_key->state = entry->previous;
		if (entry->deleted != NULL)
			index_build_deleted_unref(own_key, entry->deleted);
		if (!entry->is_delete)
			index_build_write_unref(own_key);
		index_build_own_key_unref(row, own_key);
		rlist_del_entry(entry, in_row);
		free(entry);
	}
}

/**
 * Append a key change to row->log and update the transaction's own-key
 * state for uniqueness checks. The log retains the previous state for
 * rollback. INSERTs also retain a write_set entry for conflict detection.
 * Log entries share an owned key copy, independent of the extraction buffer.
 * Keys with NULL parts are skipped if the index is nullable.
 */
static int
index_build_log_key(struct index_build_row *row, struct tuple *tuple,
		    bool is_delete, const char *data)
{
	uint32_t count = mp_decode_array(&data);
	struct key_def *def = row->ctx->index->def->key_def;
	assert(count == def->part_count);
	const char *end = data;
	for (uint32_t i = 0; i < count; i++) {
		/* Nullable keys do not participate in uniqueness checks. */
		if (mp_typeof(*end) == MP_NIL && def->is_nullable)
			return 0;
		mp_next(&end);
	}
	struct index_build_log_entry *entry = xmalloc(sizeof(*entry));
	entry->is_delete = is_delete;
	entry->deleted = NULL;
	struct index_build_own_key *own_key =
		index_build_own_key_ref(row, data, end - data);
	entry->own_key = own_key;
	entry->previous = own_key->state;
	rlist_add_tail_entry(&row->log, entry, in_row);
	if (is_delete) {
		/* An own INSERT makes physical owners irrelevant. */
		if (!own_key->state.has_insert)
			entry->deleted =
				index_build_deleted_ref(own_key, tuple);
		struct tuple *owner = own_key->state.owner;
		if (owner != NULL &&
		    tuple_compare(owner, HINT_NONE, tuple, HINT_NONE,
				  row->ctx->pk_def) == 0)
			own_key->state.owner = NULL;
	} else {
		own_key->state.has_insert = true;
		own_key->state.owner = tuple;
		index_build_write_ref(own_key, row->txn);
	}
	return 0;
}

/**
 * Extract secondary keys from a tuple and log each as an INSERT or DELETE
 * for uniqueness checks, including all keys of a multikey index.
 * Functional index keys are supplied separately by capture_func_keys.
 */
static int
index_build_log_tuple(struct index_build_row *row, struct tuple *tuple,
		      bool is_delete)
{
	if (tuple == NULL || !row->ctx->check_unique)
		return 0;
	struct index_def *def = row->ctx->index->def;
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	int rc = 0;
	assert(!def->key_def->for_func_index);
	int count = def->key_def->is_multikey ?
		tuple_multikey_count(tuple, def->key_def) : 1;
	for (int i = 0; i < count && rc == 0; i++) {
		int offset = def->key_def->is_multikey ?
			i : MULTIKEY_NONE;
		if (tuple_key_is_excluded(tuple, def->key_def, offset))
			continue;
		const char *key = tuple_extract_key(tuple, def->key_def,
						    offset, NULL);
		if (key == NULL)
			rc = -1;
		else
			rc = index_build_log_key(row, tuple,
						 is_delete, key);
	}
	region_truncate(region, svp);
	return rc;
}

static int
index_build_log_captured_key(struct tuple *tuple, bool is_delete,
			     const char *key, void *arg)
{
	return index_build_log_key(arg, tuple, is_delete, key);
}

/**
 * Log the row's old and new keys for uniqueness checks, with DELETEs
 * preceding INSERTs.
 * For both unique and non-unique functional indexes, retain computed keys
 * in engine state for later insertion and rollback.
 */
static int
index_build_capture_row(struct index_build_row *row)
{
	struct index_build_ctx *ctx = row->ctx;
	if (ctx->index->def->key_def->for_func_index) {
		assert(ctx->vtab->capture_func_keys != NULL);
		return ctx->vtab->capture_func_keys(ctx->index, row->old_tuple,
			row->new_tuple, ctx->check_unique ?
			index_build_log_captured_key : NULL, row, &row->state);
	}
	if (index_build_log_tuple(row, row->old_tuple, true) != 0)
		return -1;
	return index_build_log_tuple(row, row->new_tuple, false);
}

/**
 * Check the row's INSERT keys for uniqueness against the prepared index
 * contents, taking this transaction's preceding changes into account.
 */
static int
index_build_check_unique(struct index_build_row *row)
{
	struct index_build_ctx *ctx = row->ctx;
	struct index_build_log_entry *entry;
	rlist_foreach_entry(entry, &row->log, in_row) {
		if (entry->is_delete)
			continue;
		struct index_build_own_key *own_key = entry->own_key;
		struct tuple *owner = entry->previous.owner;
		if (!entry->previous.has_insert) {
			uint32_t count = ctx->index->def->key_def->part_count;
			if (ctx->vtab->get_prepared(ctx->index, own_key->key,
						    count, &owner) != 0)
				return -1;
			/*
			 * Without an own INSERT, a DELETE only removes its
			 * primary-key owner. The scan can expose another owner
			 * of this key while this transaction yields.
			 *
			 * All DELETEs in this row precede its INSERTs, so this
			 * set contains exactly the preceding removed owners.
			 */
			if (owner != NULL) {
				struct index_build_deleted probe = {
					.tuple = owner,
				};
				struct index_build_deleted *deleted =
					index_build_deleted_set_search(
						&own_key->deleted, &probe);
				if (deleted != NULL)
					owner = NULL;
			}
		}
		if (txn_check_can_continue(row->txn) != 0)
			return -1;
		if (owner != NULL &&
		    tuple_compare(owner, HINT_NONE, row->new_tuple, HINT_NONE,
				  ctx->pk_def) != 0) {
			diag_set(ClientError, ER_TUPLE_FOUND,
				 ctx->index->def->name,
				 ctx->index->def->space_name,
				 tuple_str(owner), tuple_str(row->new_tuple),
				 owner, row->new_tuple);
			return -1;
		}
	}
	return 0;
}

/**
 * Abort other in-progress (not prepared) transactions with conflicting
 * write_set entries. Prepare introduces new_tuple's keys, so it checks INSERT
 * log entries. Rolling back a concurrent statement restores old_tuple and its
 * keys, so it checks DELETE log entries for writers conflicting with those
 * keys.
 */
static void
index_build_abort_writers(struct index_build_row *row, bool is_delete)
{
	struct key_def *def = row->ctx->write_set.key_def;
	struct index_build_log_entry *entry;
	rlist_foreach_entry(entry, &row->log, in_row) {
		if (entry->is_delete != is_delete)
			continue;
		/*
		 * Entries are ordered by secondary key, then by txn address.
		 * Search with txn == NULL to start at the first entry for
		 * this key.
		 */
		const char *data = entry->own_key->key;
		struct index_build_write probe = {.txn = NULL, .key = data};
		struct index_build_write *write =
			index_build_write_set_nsearch(&row->ctx->write_set,
						      &probe);
		while (write != NULL &&
		       key_compare(data, def->part_count, HINT_NONE,
				   write->key, def->part_count, HINT_NONE,
				   def) == 0) {
			struct txn *txn = write->txn;
			if (txn != row->txn &&
			    (txn->status == TXN_INPROGRESS ||
			     txn->status == TXN_IN_READ_VIEW))
				txn_abort_with_conflict(txn);
			write = index_build_write_set_next(&row->ctx->write_set,
							   write);
		}
	}
}

static struct index_build_row *
index_build_row_new(struct index_build_ctx *ctx, struct rlist *rows,
		    struct tuple *old_tuple, struct tuple *new_tuple,
		    bool is_main)
{
	struct index_build_row *row = xcalloc(1, sizeof(*row));
	row->ctx = ctx;
	row->txn = in_txn();
	row->old_tuple = old_tuple;
	row->new_tuple = new_tuple;
	row->is_main = is_main;
	if (old_tuple != NULL)
		tuple_ref(old_tuple);
	if (new_tuple != NULL)
		tuple_ref(new_tuple);
	rlist_create(&row->log);
	rlist_add_tail_entry(rows, row, link);
	return row;
}

/**
 * Undo a captured row's index changes and release its engine state.
 * Use captured functional keys without calling the index function again.
 */
static void
index_build_row_rollback(struct index_build_row *row)
{
	struct index_build_ctx *ctx = row->ctx;
	const struct index_build_vtab *vtab = ctx->vtab;
	struct txn *txn = row->txn;
	bool had_stmt_rollback_flag = txn_has_flag(txn, TXN_STMT_ROLLBACK);
	txn_set_flags(txn, TXN_STMT_ROLLBACK);
	/* DML restores old keys. A batch removes its copied keys. */
	if (!row->is_main)
		index_build_abort_writers(row, true);
	int rc = 0;
	if (row->is_main) {
		rc = vtab->rollback_main(ctx->index, row->new_tuple,
					 row->is_applied, row->state);
	} else if (vtab->rollback_concurrent != NULL) {
		struct tuple *old_tuple =
			row->is_applied ? row->old_tuple : NULL;
		struct tuple *new_tuple =
			row->is_applied ? row->new_tuple : NULL;
		rc = vtab->rollback_concurrent(ctx->index, old_tuple, new_tuple,
					       row->state);
	}
	if (!had_stmt_rollback_flag)
		txn_clear_flags(txn, TXN_STMT_ROLLBACK);
	if (rc != 0)
		diag_move(diag_get(), &ctx->diag);
}

static void
index_build_row_delete(struct index_build_row *row, bool rollback)
{
	index_build_untrack(row, rollback);
	if (row->old_tuple != NULL)
		tuple_unref(row->old_tuple);
	if (row->new_tuple != NULL)
		tuple_unref(row->new_tuple);
	rlist_del_entry(row, link);
	free(row);
}

/**
 * Finalize engine state and release all rows captured for a statement
 * or batch, without undoing their index changes.
 */
static void
index_build_rows_commit(struct rlist *rows)
{
	struct index_build_row *row, *next;
	rlist_foreach_entry_safe_reverse(row, rows, link, next) {
		row->ctx->vtab->commit(row->ctx->index, row->state);
		index_build_row_delete(row, false);
	}
}

/**
 * Roll back and release a statement's or batch's rows in reverse order.
 * Release each row's write_set references before undoing the previous row.
 */
static void
index_build_rows_rollback(struct rlist *rows)
{
	struct index_build_row *row, *next;
	rlist_foreach_entry_safe_reverse(row, rows, link, next) {
		index_build_row_rollback(row);
		index_build_row_delete(row, true);
	}
}

/**
 * Finalize the build's captured state when the source statement commits.
 * The engine has already committed the source changes.
 */
static int
index_build_stmt_commit(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_stmt *stmt = trigger->data;
	index_build_rows_commit(&stmt->rows);
	rlist_del_entry(stmt, link);
	return 0;
}

/** Undo captured rows in reverse order, including savepoint rollback. */
static int
index_build_stmt_rollback(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_stmt *stmt = trigger->data;
	index_build_rows_rollback(&stmt->rows);
	rlist_del_entry(stmt, link);
	return 0;
}

/**
 * Check whether a tuple belongs to the prepared scan prefix.
 * If only the current unprepared batch has passed it, request a rescan
 * of that batch.
 */
static bool
index_build_is_passed(struct index_build_ctx *ctx, struct tuple *tuple)
{
	if (tuple == NULL)
		return false;
	if (ctx->scan_done)
		return true;
	if (ctx->cursor != NULL &&
	    tuple_compare(tuple, HINT_NONE, ctx->cursor, HINT_NONE,
			  ctx->pk_def) <= 0)
		return true;
	/*
	 * A concurrent change in (cursor, batch_cursor] affects the range
	 * already scanned by the current, unprepared batch. The batch may
	 * have captured an old version or missed a newly inserted tuple.
	 * Restart it from cursor so the main loop picks up the change.
	 */
	if (ctx->batch_cursor != NULL &&
	    tuple_compare(tuple, HINT_NONE, ctx->batch_cursor, HINT_NONE,
			  ctx->pk_def) <= 0)
		ctx->restart = true;
	return false;
}

/** Inject a partial prepare failure independently of engine allocations. */
static int
index_build_prepare_check(void)
{
	ERROR_INJECT_COUNTDOWN(ERRINJ_BUILD_INDEX_PREPARE_COUNTDOWN, {
		diag_set(ClientError, ER_INJECTION, "index build prepare");
		return -1;
	});
	return 0;
}

/**
 * Apply a concurrent statement to the building index at transaction prepare.
 * Update rows already passed by the cursor. The main loop will copy rows
 * ahead of it. Abort writers with conflicting new keys in both cases.
 */
static int
index_build_stmt_prepare(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_stmt *stmt = trigger->data;
	struct index_build_ctx *ctx = stmt->ctx;
	struct index_build_row *row;
	rlist_foreach_entry(row, &stmt->rows, link) {
		struct tuple *old_tuple = row->old_tuple;
		struct tuple *new_tuple = row->new_tuple;
		/* A source statement cannot change the primary key. */
		assert(old_tuple == NULL || new_tuple == NULL ||
		       tuple_compare(old_tuple, HINT_NONE, new_tuple, HINT_NONE,
				     ctx->pk_def) == 0);
		struct tuple *tuple = old_tuple != NULL ? old_tuple : new_tuple;
		if (index_build_is_passed(ctx, tuple)) {
			if (index_build_prepare_check() != 0)
				return -1;
			int rc = ctx->vtab->replace_concurrent(ctx->index,
				stmt->stmt, old_tuple, new_tuple, row->state);
			if (rc != 0)
				return -1;
			row->is_applied = true;
		}
		index_build_abort_writers(row, false);
		/* Keep keys for rollback invalidation, until txn completion. */
	}
	return 0;
}

/**
 * Validate a source tuple against the new format, allowing the engine
 * to handle its physical representation.
 */
static int
index_build_validate_tuple(struct index_build_ctx *ctx, struct tuple *tuple)
{
	if (ctx->vtab->validate_tuple != NULL)
		return ctx->vtab->validate_tuple(ctx->index, ctx->format,
						 tuple);
	return tuple_validate(ctx->format, tuple);
}

/**
 * Capture one old/new tuple pair of a concurrent statement, validate its
 * new tuple, check uniqueness and reserve resources for prepare. Register
 * its keys before uniqueness lookups or quota reservations can yield.
 */
static int
index_build_collect_stmt(struct tuple *old_tuple, struct tuple *new_tuple,
			 void *arg)
{
	struct index_build_stmt *stmt = arg;
	struct index_build_ctx *ctx = stmt->ctx;
	struct index_build_row *row =
		index_build_row_new(ctx, &stmt->rows,
				    old_tuple, new_tuple, false);
	if (new_tuple != NULL && index_build_validate_tuple(ctx, new_tuple) != 0)
		return -1;
	if (index_build_capture_row(row) != 0)
		return -1;
	if (index_build_check_unique(row) != 0)
		return -1;
	/*
	 * Only Vinyl uses this callback to reserve memory quota. Waiting
	 * for quota may yield, which is forbidden during prepare.
	 * We may not need to update the building index at prepare: that
	 * depends on whether the cursor has passed this row. Reserve now
	 * in case the cursor advances past it before prepare.
	 */
	if (ctx->vtab->reserve_concurrent != NULL &&
	    ctx->vtab->reserve_concurrent(ctx->index, stmt->stmt) != 0)
		return -1;
	return txn_check_can_continue(row->txn);
}

/**
 * Track a concurrent source statement by capturing its changed rows and
 * attaching prepare, commit and rollback callbacks. Attach the callbacks
 * first so failures during capture can be rolled back.
 */
static int
index_build_on_replace(struct trigger *trigger, void *event)
{
	struct index_build_ctx *ctx = trigger->data;
	if (ctx->draining) {
		diag_set(ClientError, ER_TRANSACTION_CONFLICT);
		return -1;
	}
	struct txn_stmt *source = event;
	struct index_build_stmt *stmt =
		xregion_alloc_object(&source->txn->region,
				     struct index_build_stmt);
	stmt->ctx = ctx;
	stmt->stmt = source;
	rlist_create(&stmt->rows);
	rlist_add_tail_entry(&ctx->stmts, stmt, link);
	trigger_create(&stmt->on_prepare, index_build_stmt_prepare, stmt, NULL);
	trigger_create(&stmt->on_commit, index_build_stmt_commit, stmt, NULL);
	trigger_create(&stmt->on_rollback, index_build_stmt_rollback,
		       stmt, NULL);
	txn_stmt_on_prepare(source, &stmt->on_prepare);
	txn_stmt_on_commit(source, &stmt->on_commit);
	txn_stmt_on_rollback(source, &stmt->on_rollback);
	ctx->active_checks++;
	int rc = ctx->vtab->iter_stmt(source, index_build_collect_stmt, stmt);
	if (--ctx->active_checks == 0)
		fiber_cond_signal(&ctx->checks_done);
	return rc;
}

/**
 * Write the batch's last primary key to _index_local as part of the batch
 * transaction. This local WAL write orders the batch after its prepared
 * source versions.
 */
static int
index_build_save_cursor(struct index_build_ctx *ctx, struct tuple *cursor)
{
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	uint32_t key_size;
	const char *key = tuple_extract_key(cursor, ctx->pk_def, MULTIKEY_NONE,
					    &key_size);
	if (key == NULL)
		return -1;
	size_t size = mp_sizeof_array(3) + mp_sizeof_uint(ctx->space_id) +
		mp_sizeof_uint(ctx->index->def->iid) + key_size;
	char *data = xregion_alloc(region, size);
	char *end = mp_encode_array(data, 3);
	end = mp_encode_uint(end, ctx->space_id);
	end = mp_encode_uint(end, ctx->index->def->iid);
	memcpy(end, key, key_size);
	struct credentials *user = effective_user();
	fiber_set_user(fiber(), &admin_credentials);
	int rc = box_replace(BOX_INDEX_LOCAL_ID, data, end + key_size, NULL);
	fiber_set_user(fiber(), user);
	region_truncate(region, svp);
	return rc;
}

/**
 * Apply the batch's copied rows to the building index during prepare.
 * Advance the build cursor only after every insertion succeeds.
 */
static int
index_build_batch_prepare(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_batch *batch = trigger->data;
	struct index_build_ctx *ctx = batch->ctx;
	if (ctx->restart) {
		diag_set(ClientError, ER_TRANSACTION_CONFLICT);
		return -1;
	}
	struct index_build_row *row;
	rlist_foreach_entry(row, &batch->rows, link) {
		if (index_build_prepare_check() != 0)
			return -1;
		if (ctx->vtab->insert_main(ctx->index, row->new_tuple,
					   row->state) != 0)
			return -1;
		row->is_applied = true;
		index_build_abort_writers(row, false);
	}
	batch->old_cursor = ctx->cursor;
	ctx->cursor = ctx->batch_cursor;
	tuple_ref(ctx->cursor);
	/* The rollback trigger must now restore the previous ctx->cursor. */
	batch->advanced = true;
	return 0;
}

/**
 * Finalize the batch's index changes after its source versions have committed,
 * and release captured rows and engine state. Wake the builder once the batch
 * has completed.
 */
static int
index_build_batch_commit(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_batch *batch = trigger->data;
	index_build_rows_commit(&batch->rows);
	if (batch->old_cursor != NULL)
		tuple_unref(batch->old_cursor);
	batch->ctx->batch_cursor = NULL;
	batch->is_done = true;
	fiber_wakeup(batch->fiber);
	return 0;
}

/** Restore both physical entries and the previous prepared prefix. */
static int
index_build_batch_rollback(struct trigger *trigger, void *event)
{
	(void)event;
	struct index_build_batch *batch = trigger->data;
	index_build_rows_rollback(&batch->rows);
	if (batch->advanced) {
		tuple_unref(batch->ctx->cursor);
		batch->ctx->cursor = batch->old_cursor;
	}
	batch->ctx->batch_cursor = NULL;
	batch->is_done = true;
	fiber_wakeup(batch->fiber);
	return 0;
}

/**
 * Build the next primary-key range in one batch transaction.
 * Return 0 on success, 1 if the batch must be retried, or -1 on error.
 * Wait for the batch's commit or rollback callback before releasing its state.
 */
static int
index_build_run_batch(struct index_build_ctx *ctx, struct index *pk, int limit)
{
	if (box_txn_begin() != 0)
		return -1;
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	box_txn_set_isolation(TXN_ISOLATION_READ_COMMITTED);
	struct txn *txn = in_txn();
	/*
	 * A batch may read Vinyl and then write its cursor to _index_local,
	 * a Memtx space, even with Memtx MVCC disabled. Allow this combination
	 * and retain TXN_SUPPORTS_MVCC so conflicts can abort the batch.
	 * Its only DML statement writes the cursor. Changes to the hidden
	 * index are applied and rolled back by the build callbacks.
	 */
	txn_set_flags(txn, TXN_IS_INDEX_BUILD);
	ctx->restart = false;
	struct index_build_batch batch = {.ctx = ctx, .fiber = fiber()};
	rlist_create(&batch.rows);
	struct trigger on_commit, on_rollback, on_prepare;
	trigger_create(&on_commit, index_build_batch_commit, &batch, NULL);
	trigger_create(&on_rollback, index_build_batch_rollback, &batch, NULL);
	trigger_create(&on_prepare, index_build_batch_prepare, &batch, NULL);
	txn_on_commit(txn, &on_commit);
	txn_on_rollback(txn, &on_rollback);

	const char *key = NULL;
	uint32_t count = 0;
	struct iterator *it = NULL;
	int rc = -1;
	if (txn_begin_in_engine(pk->engine, txn) != 0)
		goto done;
	if (ctx->cursor != NULL) {
		key = tuple_extract_key(ctx->cursor, ctx->pk_def, MULTIKEY_NONE,
					NULL);
		if (key == NULL)
			goto done;
		count = mp_decode_array(&key);
	}
	it = index_create_iterator(pk, ctx->cursor == NULL ? ITER_GE : ITER_GT,
				   key, count);
	if (it == NULL)
		goto done;
	for (int i = 0; i < limit; i++) {
		struct tuple *tuple;
		if (ctx->vtab->iterator_next(it, &tuple) != 0)
			goto done;
		if (txn_check_can_continue(txn) != 0)
			goto done;
		/*
		 * This transaction must write its cursor to _index_local at
		 * the end of the batch. A transaction in a read view cannot
		 * write, so there is no point in continuing the scan.
		 */
		if (ctx->restart || txn->status == TXN_IN_READ_VIEW) {
			rc = 1;
			goto done;
		}
		if (tuple == NULL) {
			ctx->scan_done = true;
			break;
		}
		struct index_build_row *row =
			index_build_row_new(ctx, &batch.rows,
					    NULL, tuple, true);
		struct tuple *previous_cursor = ctx->batch_cursor;
		ctx->batch_cursor = tuple;
		if (index_build_validate_tuple(ctx, tuple) != 0 ||
		    index_build_capture_row(row) != 0)
			goto done;
		int prepare_rc = 0;
		if (ctx->vtab->prepare_main != NULL) {
			prepare_rc = ctx->vtab->prepare_main(
				ctx->index, tuple, previous_cursor == NULL,
				&row->state);
		}
		if (prepare_rc > 0) {
			/*
			 * The engine requested an earlier end to the batch.
			 * This row has not been inserted. Release its state
			 * and key tracking, then finish the batch at the
			 * previous cursor. The next batch will reread the
			 * source after that cursor.
			 */
			assert(previous_cursor != NULL);
			ctx->vtab->rollback_main(ctx->index, tuple, false,
						 row->state);
			index_build_row_delete(row, true);
			ctx->batch_cursor = previous_cursor;
			break;
		}
		if (prepare_rc < 0 || index_build_check_unique(row) != 0)
			goto done;
	}
	/* Close the iterator now to release its resources before commit. */
	iterator_delete(it);
	it = NULL;
	/* Empty batch - there is nothing to commit. */
	if (ctx->batch_cursor == NULL) {
		rc = 0;
		goto done;
	}
	if (index_build_save_cursor(ctx, ctx->batch_cursor) != 0)
		goto done;
	txn_stmt_on_prepare(txn_last_stmt(txn), &on_prepare);
	rc = box_txn_commit();
	/*
	 * A cancellation or limbo wait timeout can make box_txn_commit()
	 * return an error while the transaction is still pending in limbo.
	 * Its commit or rollback trigger will run later and access both
	 * the stack-local batch and the building index.
	 *
	 * Wait for that trigger before returning: leaving this function
	 * would invalidate the batch, and error cleanup could destroy the
	 * index. This wait must continue even if the fiber is cancelled.
	 *
	 * Preserve the original commit error. Even if the batch eventually
	 * commits, the build must still fail with that error.
	 */
	if (!batch.is_done) {
		struct diag saved;
		diag_create(&saved);
		diag_move(diag_get(), &saved);
		while (!batch.is_done)
			fiber_yield();
		diag_move(&saved, diag_get());
		diag_destroy(&saved);
	}
done:
	/* Retry transaction conflicts, propagate other errors. */
	if (rc < 0 &&
	    box_error_code(diag_last_error(diag_get())) ==
	    ER_TRANSACTION_CONFLICT)
		rc = 1;
	if (it != NULL)
		iterator_delete(it);
	if (!batch.is_done)
		box_txn_rollback();
	if (rc != 0)
		ctx->scan_done = false;
	assert(batch.is_done);
	/* A detached transaction may still be running its other triggers. */
	trigger_clear(&on_prepare);
	trigger_clear(&on_commit);
	trigger_clear(&on_rollback);
	region_truncate(region, svp);
	return rc;
}

/**
 * Remove this build's progress record from _index_local.
 * The cursor is recorded for transaction ordering, not for resuming a
 * partially built index after recovery.
 */
static int
index_build_clear_cursor(struct index_build_ctx *ctx)
{
	char key[32];
	char *end = mp_encode_array(key, 2);
	end = mp_encode_uint(end, ctx->space_id);
	end = mp_encode_uint(end, ctx->index->def->iid);
	struct credentials *user = effective_user();
	fiber_set_user(fiber(), &admin_credentials);
	int rc = box_delete(BOX_INDEX_LOCAL_ID, 0, key, end, NULL);
	fiber_set_user(fiber(), user);
	return rc;
}

/**
 * Build without batch transactions or concurrent DML hooks.
 * With non-yielding callbacks (Memtx), successful construction reaches space
 * invalidation before existing writers can resume. With yielding callbacks
 * (Vinyl), transactions must be applied serially throughout the build,
 * including finish().
 */
static int
index_build_sync(struct index_build_ctx *ctx, struct index *pk)
{
	struct index *index = ctx->index;
	const struct index_build_vtab *vtab = ctx->vtab;
	struct iterator *it = index_create_iterator(pk, ITER_ALL, NULL, 0);
	if (it == NULL)
		return -1;
	struct tuple *tuple;
	int rc;
	while ((rc = vtab->iterator_next(it, &tuple)) == 0 && tuple != NULL) {
		void *state = NULL;
		if (index_build_validate_tuple(ctx, tuple) != 0 ||
		    (index->def->key_def->for_func_index &&
		     vtab->capture_func_keys(index, NULL, tuple, NULL, NULL,
					     &state) != 0) ||
		    (vtab->prepare_main != NULL &&
		     vtab->prepare_main(index, tuple, /*is_first_row=*/true,
					&state) != 0) ||
		    vtab->insert_main(index, tuple, state) != 0) {
			/*
			 * No successful insertion reaches this branch. Engines
			 * still undo any partial insertion using their state.
			 */
			vtab->rollback_main(index, tuple, false, state);
			rc = -1;
			break;
		}
		vtab->commit(index, state);
		ERROR_INJECT_DOUBLE(ERRINJ_BUILD_INDEX_TIMEOUT,
				    inj->dparam > 0, {
			thread_sleep(inj->dparam);
		});
	}
	iterator_delete(it);
	if (rc == 0 && vtab->finish != NULL)
		rc = vtab->finish(index);
	return rc;
}

/**
 * Stop tracking concurrent DML and release its captured build state.
 * Abort in-progress (not prepared) MVCC writers and let running on_replace
 * checks finish before removing the build hooks and releasing captured rows.
 */
static void
index_build_drain(struct index_build_ctx *ctx)
{
	ctx->draining = true;
	struct index_build_stmt *stmt, *next;
	/*
	 * These transactions may still need their prepare hooks to apply
	 * changes to the building index. Mark them as conflicted before
	 * removing the hooks so they cannot commit with missing index entries.
	 */
	rlist_foreach_entry(stmt, &ctx->stmts, link) {
		struct txn *txn = stmt->stmt->txn;
		if (txn_has_flag(txn, TXN_SUPPORTS_MVCC) &&
		    (txn->status == TXN_INPROGRESS ||
		     txn->status == TXN_IN_READ_VIEW))
			txn_abort_with_conflict(txn);
	}
	/*
	 * Wait for existing checks to stop using this context. New transactions
	 * may start while we wait, but on_replace remains installed and checks
	 * draining flag, rejecting their changes to this space with a conflict.
	 */
	while (ctx->active_checks != 0)
		fiber_cond_wait(&ctx->checks_done);
	trigger_clear(&ctx->on_replace);
	/*
	 * Prepared transactions survive the loop above, but we remove their
	 * rollback hooks below. That's not a problem. alter_space_do() checks
	 * DDL status and publishes without yielding. After publication, a yield
	 * before commit rolls the DDL back. During commit, WAL/limbo order the
	 * DDL after prepared writers, so cascading rollback destroys the new
	 * index before their rollback.
	 */
	rlist_foreach_entry_safe(stmt, &ctx->stmts, link, next) {
		trigger_clear(&stmt->on_prepare);
		trigger_clear(&stmt->on_commit);
		trigger_clear(&stmt->on_rollback);
		/* Release captured resources without undoing source changes. */
		index_build_rows_commit(&stmt->rows);
		rlist_del_entry(stmt, link);
	}
}

int
index_build(struct space *src_space, struct index *new_index,
	    struct tuple_format *new_format, bool check_unique_constraint,
	    const struct index_build_vtab *vtab, bool can_yield,
	    int yield_loops)
{
	struct index *pk = index_find(src_space, 0);
	if (pk == NULL)
		return -1;
	struct errinj *inj = errinj(ERRINJ_BUILD_INDEX, ERRINJ_INT);
	if (inj != NULL && inj->iparam == (int)new_index->def->iid) {
		diag_set(ClientError, ER_INJECTION, "build index");
		return -1;
	}
	if (can_yield && space_by_id(BOX_INDEX_LOCAL_ID) == NULL) {
		if (space_is_system(src_space) || index_size(pk) == 0) {
			can_yield = false;
		} else {
			diag_set(ClientError, ER_UNSUPPORTED, "index build",
				 "schema versions before 3.10.0. "
				 "Run box.schema.upgrade()");
			return -1;
		}
	}
	struct index_build_ctx ctx = {
		.index = new_index,
		.format = new_format,
		.vtab = vtab,
		.pk_def = pk->def->key_def,
		.space_id = src_space->def->id,
		.check_unique = check_unique_constraint &&
			new_index->def->opts.is_unique &&
			new_index->def->iid != 0,
	};
	if (!can_yield)
		return index_build_sync(&ctx, pk);
	index_build_write_set_new(&ctx.write_set);
	ctx.write_set.key_def = new_index->def->key_def;
	rlist_create(&ctx.stmts);
	diag_create(&ctx.diag);
	fiber_cond_create(&ctx.checks_done);
	int rc = -1;
	assert(in_txn() == NULL);
	trigger_create(&ctx.on_replace, index_build_on_replace, &ctx, NULL);
	trigger_add(&src_space->on_replace, &ctx.on_replace);
	/*
	 * Earlier statements have no build hooks and cannot be replayed.
	 * New statements will be captured by on_replace installed above.
	 */
	struct txn *writer;
	rlist_foreach_entry(writer, &txns, in_txns) {
		/*
		 * Prepared transactions can no longer be aborted this way.
		 * INPROGRESS does not imply MVCC support: a non-MVCC DDL
		 * transaction may yield under AlterYieldGuard. The DDL
		 * transaction that started this build also remains in txns
		 * after being detached from the fiber.
		 */
		if (writer->status != TXN_INPROGRESS ||
		    !txn_has_flag(writer, TXN_SUPPORTS_MVCC))
			continue;
		struct txn_stmt *stmt;
		stailq_foreach_entry(stmt, &writer->stmts, next) {
			if (stmt->space == src_space) {
				txn_abort_with_conflict(writer);
				break;
			}
		}
	}
	/*
	 * Prepared writers need not finish before the scan: they cannot add
	 * statements. With MVCC (Memtx or Vinyl), reads track dependencies on
	 * source versions, so a source rollback aborts a dependent active
	 * batch. In Memtx without MVCC, a batch cannot yield between reading
	 * and prepare, so its sources cannot roll back during that interval.
	 *
	 * After prepare, the progress write to _index_local puts the batch into
	 * the normal WAL and limbo queues behind earlier prepared writers.
	 * Queue ordering and cascading rollback prevent the batch from
	 * committing a copied version whose source rolls back.
	 */
	while (!ctx.scan_done && diag_is_empty(&ctx.diag)) {
		rc = index_build_run_batch(&ctx, pk, yield_loops);
		if (rc < 0)
			break;
		ERROR_INJECT_YIELD(ERRINJ_BUILD_INDEX_DELAY);
		if (fiber_is_cancelled()) {
			diag_set(FiberIsCancelled);
			rc = -1;
			break;
		}
	}
	if (!diag_is_empty(&ctx.diag)) {
		diag_move(&ctx.diag, diag_get());
		rc = -1;
	}
	if (rc >= 0) {
		rc = index_build_clear_cursor(&ctx);
		if (rc == 0 && vtab->finish != NULL)
			rc = vtab->finish(new_index);
	} else {
		struct diag saved;
		diag_create(&saved);
		diag_move(diag_get(), &saved);
		index_build_clear_cursor(&ctx);
		diag_move(&saved, diag_get());
		diag_destroy(&saved);
	}
	index_build_drain(&ctx);
	if (ctx.cursor != NULL)
		tuple_unref(ctx.cursor);
	assert(index_build_write_set_empty(&ctx.write_set));
	fiber_cond_destroy(&ctx.checks_done);
	diag_destroy(&ctx.diag);
	return rc;
}
