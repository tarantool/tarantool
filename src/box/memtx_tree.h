#ifndef TARANTOOL_BOX_MEMTX_TREE_H_INCLUDED
#define TARANTOOL_BOX_MEMTX_TREE_H_INCLUDED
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

#include "index_build.h"

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

struct tuple;
struct index;
struct index_def;
struct index_read_view;
struct memtx_engine;
struct memtx_sort_data_writer;

struct index *
memtx_tree_index_new(struct memtx_engine *memtx, struct index_def *def);

/**
 * Dump the index sort data via the given writer.
 */
int
memtx_tree_index_read_view_dump_sort_data(
	struct index_read_view *base, int tuple_count,
	struct memtx_sort_data_writer *msd, bool *have_more);

/**
 * Build the index using the O(n) sort algorithm with MemTX sort data.
 */
int
memtx_tree_index_build_using_sort_data(struct index *base,
				       struct memtx_sort_data_reader *reader);

/**
 * Capture functional keys and pass them to cb, old keys before new ones.
 * The callback may be NULL. Key memory is valid only during the callback.
 */
int
memtx_tree_func_build_capture_keys(struct index *index, struct tuple *old_tuple,
				   struct tuple *new_tuple,
				   index_build_key_f cb, void *arg,
				   void **state);

/** Apply a captured functional replacement without evaluating its function. */
int
memtx_tree_func_build_replace(struct index *index, struct tuple *old_tuple,
			      struct tuple *new_tuple, void *state);

/**
 * Undo the captured replacement without releasing state or captured keys.
 * Accepts NULL and state whose changes have already been undone.
 */
void
memtx_tree_func_build_rollback(struct index *index, void *state);

/**
 * Release captured keys and undo state without changing the index.
 * Call rollback first if changes must be undone. Accepts NULL.
 */
void
memtx_tree_func_build_finish(void *state);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */

#endif /* TARANTOOL_BOX_MEMTX_TREE_H_INCLUDED */
