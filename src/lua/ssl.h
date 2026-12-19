/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#pragma once

#if defined(__cplusplus)
extern "C" {
#endif

struct lua_State;

/** Register the internal.ssl module. */
void
tarantool_lua_ssl_init(struct lua_State *L);

#if defined(__cplusplus)
} /* extern "C" */
#endif
