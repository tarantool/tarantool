/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

struct lua_State;

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

/** Search a VECTOR index in the current transaction. */
int
lbox_vector_search(struct lua_State *L);

/** Search a VECTOR index in a read view. */
int
lbox_vector_read_view_search(struct lua_State *L);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
