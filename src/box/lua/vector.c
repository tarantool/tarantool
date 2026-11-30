/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "box/lua/vector.h"

#include <lauxlib.h>
#include <lua.h>
#include <stdbool.h>
#include <stdint.h>

#include "box/error.h"
#include "box/lua/misc.h"
#include "box/lua/read_view.h"
#include "box/lua/tuple.h"
#include "box/memtx_vector.h"
#include "box/port.h"
#include "fiber.h"
#include "lua/msgpack.h"
#include "lua/utils.h"
#include "mpstream/mpstream.h"
#include "small/region.h"

/** Encode the query and return the matching tuples and optional distances. */
static int
lbox_vector_search_impl(struct lua_State *L, bool is_read_view)
{
	uint32_t ctypeid;
	if (lua_gettop(L) != 9 ||
	    (is_read_view ? !lua_istable(L, 1) : !lua_isnumber(L, 1)) ||
	    !lua_isnumber(L, 2) || luaL_tocpointer(L, 3, &ctypeid) == NULL ||
	    ctypeid != CTID_EMBEDDING || !lua_isnumber(L, 4) ||
	    !lua_isnumber(L, 5) || !lua_isnumber(L, 6) ||
	    !(lua_isnil(L, 7) || lua_type(L, 7) == LUA_TSTRING) ||
	    !lua_isboolean(L, 9))
		return luaL_error(L, "Invalid VECTOR search arguments");
	uint32_t space_id = is_read_view ? 0 : lua_tonumber(L, 1);
	uint32_t index_id = lua_tonumber(L, 2);
	bool with_distance = lua_toboolean(L, 9);
	struct memtx_vector_search_opts opts = {0};
	opts.limit = lua_tonumber(L, 4);
	opts.timeout = lua_tonumber(L, 5);
	opts.ef_search = lua_tonumber(L, 6);
	opts.filter_field = lua_tolstring(L, 7, &opts.filter_field_len);
	struct region *region = &fiber()->gc;
	size_t svp = region_used(region);
	struct mpstream stream;
	mpstream_init(&stream, region, region_reserve_cb, region_alloc_cb,
		      luamp_error, L);
	if (luamp_convert_key(L, luaL_msgpack_default, &stream, 3) != 0)
		goto fail;
	mpstream_flush(&stream);
	opts.key = xregion_join(region, region_used(region) - svp);
	size_t size;
	if (!lua_isnil(L, 8)) {
		opts.filter = lbox_encode_tuple_on_gc(L, 8, &size);
		if (opts.filter == NULL)
			goto fail;
	}
	double *distances = NULL;
	if (with_distance && opts.limit > 0 && opts.limit <= 1024) {
		distances = region_alloc_array(region, double, opts.limit,
					       &size);
		if (distances == NULL) {
			diag_set(OutOfMemory, size, "region_alloc_array",
				 "VECTOR distances");
			goto fail;
		}
	}
	struct space_read_view_handle *space = NULL;
	if (is_read_view) {
		/* A metamethod may have closed the view during encoding. */
		lua_pushliteral(L, "_cspace");
		lua_rawget(L, 1);
		if (lua_isnil(L, -1)) {
			diag_set(ClientError, ER_READ_VIEW_CLOSED);
			goto fail;
		}
		space = lbox_check_space_read_view_handle(L, -1);
	}
	struct port port;
	port_c_create(&port);
	int rc;
	if (is_read_view) {
		rc = memtx_vector_read_view_search(space, index_id, &opts,
						   &port, distances);
	} else {
		rc = memtx_vector_search(space_id, index_id, &opts, &port,
					 distances);
	}
	uint32_t count = ((struct port_c *)&port)->size;
	if (rc == 0)
		port_dump_lua(&port, L, PORT_DUMP_LUA_MODE_TABLE);
	port_destroy(&port);
	if (rc != 0)
		goto fail;
	if (with_distance) {
		lua_pushnil(L);
		lua_createtable(L, count, 0);
		for (uint32_t i = 0; i < count; ++i) {
			lua_pushnumber(L, distances[i]);
			lua_rawseti(L, -2, i + 1);
		}
	}
	region_truncate(region, svp);
	return with_distance ? 3 : 1;
fail:
	region_truncate(region, svp);
	return luaT_error(L);
}

int
lbox_vector_search(struct lua_State *L)
{
	return lbox_vector_search_impl(L, false);
}

int
lbox_vector_read_view_search(struct lua_State *L)
{
	return lbox_vector_search_impl(L, true);
}
