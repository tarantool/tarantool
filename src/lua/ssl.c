/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Copyright 2010-2026, Tarantool AUTHORS, please see AUTHORS file.
 */
#include "lua/ssl.h"

#include <lua.h>
#include <lauxlib.h>

#include "core/coio_task.h"
#include "core/fiber.h"
#include "core/ssl.h"
#include "lua/error.h"
#include "lua/utils.h"

/** Reserve -1 for a failure to allocate the coio task. */
static ssize_t
ssl_cert_parse_worker(va_list ap)
{
	const char *data = va_arg(ap, const char *);
	size_t size = va_arg(ap, size_t);
	struct ssl_cert_info **out = va_arg(ap, struct ssl_cert_info **);
	return ssl_cert_info_parse(data, size, out) != 0;
}

/** Convert a parsed bundle under a protected Lua call. */
static int
luaT_ssl_push_inventory(struct lua_State *L)
{
	struct ssl_cert_info **out = lua_touserdata(L, 1);
	lua_newtable(L);
	int index = 1;
	for (struct ssl_cert_info *info = *out; info != NULL;
	     info = info->next) {
		lua_createtable(L, 0, 4);
		lua_pushnumber(L, info->not_after);
		lua_setfield(L, -2, "expiration");
		lua_pushstring(L, info->issuer);
		lua_setfield(L, -2, "cert_cn_issuer");
		lua_pushstring(L, info->subject);
		lua_setfield(L, -2, "cert_cn_subject");
		lua_pushstring(L, info->serial);
		lua_setfield(L, -2, "serial_number_cert");
		lua_rawseti(L, -2, index++);
	}
	return 1;
}

/** Parse a PEM bundle off the TX thread. */
static int
luaT_ssl_parse(struct lua_State *L)
{
	size_t size;
	const char *data = luaL_checklstring(L, 1, &size);
	struct ssl_cert_info *out = NULL;
	/* Either push may raise an error, so parse only after both succeed. */
	lua_pushcfunction(L, luaT_ssl_push_inventory);
	lua_pushlightuserdata(L, &out);
	ssize_t rc = coio_call(ssl_cert_parse_worker, data, size, &out);
	if (fiber_is_cancelled()) {
		ssl_cert_info_delete(out);
		diag_set(FiberIsCancelled);
		return luaT_error(L);
	}
	if (rc < 0)
		diag_set(OutOfMemory, sizeof(struct coio_task), "calloc",
			 "coio_call");
	if (rc != 0)
		return luaT_push_nil_and_error(L);
	int status = lua_pcall(L, 1, 1, 0);
	ssl_cert_info_delete(out);
	if (status != 0)
		return lua_error(L);
	return 1;
}

void
tarantool_lua_ssl_init(struct lua_State *L)
{
	static const struct luaL_Reg methods[] = {
		{"parse", luaT_ssl_parse},
		{NULL, NULL},
	};
	luaT_newmodule(L, "internal.ssl", methods);
	lua_pop(L, 1);
}
