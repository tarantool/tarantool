/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

struct lua_State;

#if defined(__cplusplus)
extern "C" {
#endif /* defined(__cplusplus) */

/** Get a space read view handle from the Lua stack. */
struct space_read_view_handle *
lbox_check_space_read_view_handle(struct lua_State *L, int idx);

void
box_lua_read_view_init(struct lua_State *L);

#if defined(__cplusplus)
} /* extern "C" */
#endif /* defined(__cplusplus) */
