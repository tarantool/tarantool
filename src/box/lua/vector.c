/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "box/lua/vector.h"

#include <lauxlib.h>
#include <lua.h>
#include <stdint.h>

#include "box/error.h"
#include "box/lua/tuple.h"
#include "box/memtx_vector.h"
#include "box/port.h"
#include "fiber.h"
#include "lua/msgpack.h"
#include "lua/utils.h"
#include "mpstream/mpstream.h"
#include "small/region.h"

int
lbox_vector_search(struct lua_State *L)
{
	uint32_t ctypeid;
	if (lua_gettop(L) != 4 || !lua_isnumber(L, 1) ||
	    !lua_isnumber(L, 2) || luaL_tocpointer(L, 3, &ctypeid) == NULL ||
	    ctypeid != CTID_EMBEDDING || !lua_isnumber(L, 4))
		return luaL_error(L, "Invalid VECTOR search arguments");
	uint32_t space_id = lua_tonumber(L, 1);
	uint32_t index_id = lua_tonumber(L, 2);
	struct memtx_vector_search_opts opts = {0};
	opts.limit = lua_tonumber(L, 4);
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	struct mpstream stream;
	mpstream_init(&stream, region, region_reserve_cb, region_alloc_cb,
		      luamp_error, L);
	if (luamp_convert_key(L, luaL_msgpack_default, &stream, 3) != 0)
		goto fail;
	mpstream_flush(&stream);
	opts.key = xregion_join(region, region_used(region) - svp);
	struct port port;
	port_c_create(&port);
	int rc = memtx_vector_search(space_id, index_id, &opts, &port);
	if (rc == 0)
		port_dump_lua(&port, L, PORT_DUMP_LUA_MODE_TABLE);
	port_destroy(&port);
	if (rc != 0)
		goto fail;
	region_truncate(region, svp);
	return 1;
fail:
	region_truncate(region, svp);
	return luaT_error(L);
}
