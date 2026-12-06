#pragma once

#include <stdbool.h>
#include "space.h"
#include "tuple_format.h"

struct txn_stmt;

#if defined(__cplusplus)
extern "C" {
#endif

/** Visit each old/new tuple pair of a statement in execution order. */
typedef int
(*index_build_stmt_iter_f)(struct tuple *old_tuple, struct tuple *new_tuple,
			   void *arg);

/** Visit a captured key (a MessagePack array borrowed during this call). */
typedef int
(*index_build_key_f)(struct tuple *tuple, bool is_delete, const char *key,
		     void *arg);

/** Engine operations for an index hidden until the build completes. */
struct index_build_vtab {
	/** Read the source in the physical representation used by the index. */
	int (*iterator_next)(struct iterator *it, struct tuple **tuple);
	/** Validate an engine tuple. NULL uses tuple_validate(). */
	int (*validate_tuple)(struct index *index, struct tuple_format *format,
			      struct tuple *tuple);
	/**
	 * Capture functional keys before reservation. Call cb, if non-NULL,
	 * for old keys before new keys. Retain engine keys in *state.
	 */
	int (*capture_func_keys)(struct index *index, struct tuple *old_tuple,
				 struct tuple *new_tuple, index_build_key_f cb,
				 void *arg, void **state);
	/**
	 * Capture the source version and reserve resources. May yield.
	 * is_first_row is true for the first row of a batch and for every row
	 * when building without batches. Return 0 on success, -1 on error,
	 * or 1 to finish the current batch without this row. Return 1 only
	 * if is_first_row is false.
	 * State, including a partial capture, is released by rollback_main.
	 * NULL if the engine needs no separate preparation for main rows.
	 */
	int (*prepare_main)(struct index *index, struct tuple *tuple,
			    bool is_first_row, void **state);
	/** Insert at batch prepare, without yielding. */
	int (*insert_main)(struct index *index, struct tuple *tuple,
			   void *state);
	/**
	 * Finalize inserts and release state, without yielding or failing.
	 * Also used to detach concurrent rows at the end of the build.
	 * State may be NULL if the row has no engine resources.
	 */
	void (*commit)(struct index *index, void *state);
	/**
	 * Undo insertions and release state, even before prepare. is_applied
	 * means insert_main completed successfully. Any insertions left by a
	 * failed call must be tracked in state and undone even if is_applied is
	 * false. State may be NULL.
	 */
	int (*rollback_main)(struct index *index, struct tuple *tuple,
			     bool is_applied, void *state);
	/** Find a prepared or committed tuple, without reader clarification. */
	int (*get_prepared)(struct index *index, const char *key,
			    uint32_t part_count, struct tuple **result);
	/** Reserve all possible changes of the source statement. May yield. */
	int (*reserve_concurrent)(struct index *index, struct txn_stmt *stmt);
	/** Apply the passed portion of the statement, without yielding. */
	int (*replace_concurrent)(struct index *index, struct txn_stmt *stmt,
				  struct tuple *old_tuple,
				  struct tuple *new_tuple, void *state);
	/** Undo applied changes and release resources, without yielding. */
	int (*rollback_concurrent)(struct index *index, struct tuple *old_tuple,
				   struct tuple *new_tuple, void *state);
	/** Enumerate rows while their original values are available. */
	int (*iter_stmt)(struct txn_stmt *stmt, index_build_stmt_iter_f cb,
			 void *arg);
	/** Make the index durable while on_replace is still installed. */
	int (*finish)(struct index *index);
};

/** Enumerate an ordinary single-row statement. */
int
generic_index_build_iter_stmt(struct txn_stmt *stmt,
			      index_build_stmt_iter_f cb, void *arg);

/**
 * Build an index in read-prepared batches if can_yield is true. The caller
 * must detach its DDL transaction. Otherwise, build without batch transactions
 * or concurrent DML hooks.
 *
 * Passing false requires either:
 * - Serial transaction application: no other in-progress writers at entry
 *   or during the build, including finish(). Examples are bootstrap and
 *   remote recovery: the bootstrap fiber or applier finishes the current
 *   DDL before applying the next transaction, even if a callback yields.
 * - Engine callbacks that never yield. A successful build must then reach
 *   space invalidation without yielding, so existing writers are aborted
 *   before they can resume.
 * Thus can_yield is not an arbitrary option: false does not itself prevent
 * callbacks from yielding.
 */
int
index_build(struct space *src_space, struct index *new_index,
	    struct tuple_format *new_format, bool check_unique_constraint,
	    const struct index_build_vtab *vtab, bool can_yield,
	    int yield_loops);

#if defined(__cplusplus)
} /* extern "C" */
#endif
