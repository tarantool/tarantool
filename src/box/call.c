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

#include "box/call.h"
#include "lua/call.h"
#include "../lua/init.h" /* tarantool_lua_is_builtin_global */
#include "schema.h"
#include "session.h"
#include "fiber.h"
#include "func.h"
#include "port.h"
#include "box.h"
#include "txn.h"
#include "xrow.h"
#include "iproto_constants.h"
#include "rmean.h"
#include "small/obuf.h"
#include "small/rlist.h"
#include "tt_static.h"
#include "box/mp_box_ctx.h"
#include "salad/grp_alloc.h"

struct rlist box_on_call = RLIST_HEAD_INITIALIZER(box_on_call);

static const struct port_vtab port_msgpack_vtab;

const char *lua_call_runtime_priv_source_strs[] = {
	[LUA_CALL_RUNTIME_PRIV_SOURCE_CONFIG] = "config",
	[LUA_CALL_RUNTIME_PRIV_SOURCE_DATABASE] = "database",
	[lua_call_runtime_priv_source_MAX] = NULL,
};

/**
 * Lua call runtime privileges: (user name, function name) =>
 * struct lua_call_runtime_priv. Empty function name means universe access.
 */
static __thread struct mh_strnstrnptr_t *user_rt_access = NULL;

void
port_msgpack_create_with_ctx(struct port *base, const char *data,
			     uint32_t data_sz, struct mp_ctx *ctx)
{
	struct port_msgpack *port_msgpack = (struct port_msgpack *) base;
	memset(port_msgpack, 0, sizeof(*port_msgpack));
	port_msgpack->vtab = &port_msgpack_vtab;
	port_msgpack->data = data;
	port_msgpack->data_sz = data_sz;
	port_msgpack->ctx = ctx;
}

static const char *
port_msgpack_get_msgpack(struct port *base, uint32_t *size)
{
	struct port_msgpack *port = (struct port_msgpack *) base;
	assert(port->vtab == &port_msgpack_vtab);
	*size = port->data_sz;
	return port->data;
}

static int
port_msgpack_dump_msgpack(struct port *base, struct obuf *out,
			  struct mp_ctx *ctx)
{
	(void)ctx;
	struct port_msgpack *port = (struct port_msgpack *)base;
	assert(port->vtab == &port_msgpack_vtab);
	size_t size = port->data_sz;
	if (obuf_dup(out, port->data, size) == size)
		return 0;
	diag_set(OutOfMemory, size, "obuf_dup", "port->data");
	return -1;
}

extern void
port_msgpack_dump_lua(struct port *base, struct lua_State *L,
		      enum port_dump_lua_mode mode);

extern const char *
port_msgpack_dump_plain(struct port *base, uint32_t *size);

void
port_msgpack_destroy(struct port *base)
{
	struct port_msgpack *port = (struct port_msgpack *)base;
	assert(port->vtab == &port_msgpack_vtab);
	free(port->plain);
	if (port->ctx != NULL)
		mp_ctx_destroy(port->ctx);
}

int
port_msgpack_set_plain(struct port *base, const char *plain, uint32_t len)
{
	struct port_msgpack *port = (struct port_msgpack *)base;
	assert(port->plain == NULL);
	port->plain = (char *)malloc(len + 1);
	if (port->plain == NULL) {
		diag_set(OutOfMemory, len + 1, "malloc", "port->plain");
		return -1;
	}
	memcpy(port->plain, plain, len);
	port->plain[len] = 0;
	return 0;
}

static const struct port_vtab port_msgpack_vtab = {
	.dump_msgpack = port_msgpack_dump_msgpack,
	.dump_msgpack_16 = NULL,
	.dump_lua = port_msgpack_dump_lua,
	.dump_plain = port_msgpack_dump_plain,
	.get_msgpack = port_msgpack_get_msgpack,
	.get_vdbemem = NULL,
	.destroy = port_msgpack_destroy,
};

int
box_module_reload(const char *name)
{
	struct credentials *credentials = effective_user();
	if ((credentials->universal_access & (PRIV_X | PRIV_U)) !=
	    (PRIV_X | PRIV_U)) {
		struct user *user = user_find(credentials->uid);
		if (user != NULL)
			diag_set(AccessDeniedError, priv_name(PRIV_U),
				 schema_object_name(SC_UNIVERSE), "",
				 user->def->name);
		return -1;
	}
	return schema_module_reload(name, name + strlen(name));
}

/** Runs box_on_call triggers. */
static inline void
box_run_on_call(enum iproto_type type, const char *expr, int expr_len,
		const char *args)
{
	assert(type == IPROTO_CALL || type == IPROTO_EVAL);
	if (likely(rlist_empty(&box_on_call)))
		return;
	struct box_on_call_ctx ctx = {
		.is_eval = (type == IPROTO_EVAL),
		.expr = expr,
		.expr_len = expr_len,
		.args = args,
	};
	trigger_run(&box_on_call, &ctx);
}

int
access_check_lua_call(const char *name, uint32_t name_len)
{
	struct credentials *cr = effective_user();
	user_access_t access = PRIV_X | PRIV_U;
	/* Check for universal access. */
	access &= ~cr->universal_access;
	if (access == 0)
		return 0;
	/* Check for entity access. Don't allow to call built-ins. */
	access &= ~universe.access_lua_call[cr->auth_token].effective;
	if (access == 0 && !tarantool_lua_is_builtin_global(name, name_len))
		return 0;
	/* Check for function access if the user has usage access. */
	if ((access & PRIV_U) == 0) {
		struct access *object = access_lua_call_find(name, name_len);
		if (object != NULL &&
		    (object[cr->auth_token].effective & PRIV_X) != 0)
			return 0;
	}
	struct runtime_credentials *runtime_cr =
			fiber()->storage.runtime_credentials;
	if (runtime_cr != NULL) {
		const char *uname = runtime_cr->user_name;
		uint32_t uname_len = strlen(uname);
		if (box_lua_call_runtime_priv_is_granted(uname, uname_len, name,
							 name_len))
			return 0;
	}
	struct user *user = user_find(cr->uid);
	if (user != NULL) {
		diag_set(AccessDeniedError, priv_name(PRIV_X),
			 schema_object_name(SC_FUNCTION),
			 tt_cstr(name, name_len), user->def->name);
	}
	return -1;
}

/** Checks if the current user may execute an arbitrary Lua expression. */
static int
access_check_lua_eval(void)
{
	struct credentials *cr = effective_user();
	user_access_t access = PRIV_X | PRIV_U;
	access &= ~cr->universal_access;
	if (access == 0)
		return 0;
	access &= ~universe.access_lua_eval[cr->auth_token].effective;
	if (access == 0)
		return 0;
	struct user *user = user_find(cr->uid);
	if (user != NULL)
		diag_set(AccessDeniedError, priv_name(PRIV_X),
			 schema_object_name(SC_UNIVERSE), "", user->def->name);
	return -1;
}

int
box_process_call(struct call_request *request, struct port *port)
{
	rmean_collect(rmean_box, IPROTO_CALL, 1);
	/**
	 * Find the function definition and check access.
	 */
	const char *name = request->name;
	assert(name != NULL);
	uint32_t name_len = mp_decode_strl(&name);
	struct mp_box_ctx ctx;
	if (mp_box_ctx_create(&ctx, NULL, request->tuple_formats) != 0)
		return -1;
	struct port args;
	port_msgpack_create_with_ctx(&args, request->args,
				     request->args_end - request->args,
				     (struct mp_ctx *)&ctx);
	struct func *func = func_by_name(name, name_len);
	int rc = 0;
	if (func != NULL) {
		if (func_access_check(func) != 0) {
			rc = -1;
			goto cleanup;
		}
		box_run_on_call(IPROTO_CALL, name, name_len, request->args);
		if (func_call_no_access_check(func, &args, port) != 0) {
			rc = -1;
			goto cleanup;
		}
	} else {
		if (access_check_lua_call(name, name_len) != 0) {
			rc = -1;
			goto cleanup;
		}
		box_run_on_call(IPROTO_CALL, name, name_len, request->args);
		if (box_lua_call(name, name_len, &args, port) != 0) {
			rc = -1;
			goto cleanup;
		}
	}
cleanup:
	port_msgpack_destroy(&args);
	return rc;
}

int
box_process_eval(struct call_request *request, struct port *port)
{
	rmean_collect(rmean_box, IPROTO_EVAL, 1);
	/* Check permissions */
	if (access_check_lua_eval() != 0)
		return -1;
	struct mp_box_ctx ctx;
	if (mp_box_ctx_create(&ctx, NULL, request->tuple_formats) != 0)
		return -1;
	struct port args;
	port_msgpack_create_with_ctx(&args, request->args,
				     request->args_end - request->args,
				     (struct mp_ctx *)&ctx);
	const char *expr = request->expr;
	uint32_t expr_len = mp_decode_strl(&expr);
	box_run_on_call(IPROTO_EVAL, expr, expr_len, request->args);
	int rc = box_lua_eval(expr, expr_len, &args, port);
	port_msgpack_destroy(&args);
	return rc;
}

/**
 * Lua call runtime privilege. It is the value of user_rt_access hash table
 * nodes and owns the memory of the node strings.
 */
struct lua_call_runtime_priv {
	/**
	 * Bit mask of sources the privilege is granted by.
	 * See enum lua_call_runtime_priv_source for available sources.
	 */
	uint32_t source_mask;
	/** User name. */
	const char *uname;
	/** Function name. NULL for universe access. */
	const char *fname;
};

static struct lua_call_runtime_priv *
lua_call_runtime_priv_new(const char *uname, uint32_t uname_len,
			  const char *fname, uint32_t fname_len)
{
	struct lua_call_runtime_priv *priv;
	struct grp_alloc all = grp_alloc_initializer();
	grp_alloc_reserve_data(&all, sizeof(*priv) + uname_len + fname_len);
	grp_alloc_use(&all, xmalloc(grp_alloc_size(&all)));
	priv = grp_alloc_create_data(&all, sizeof(*priv));
	priv->source_mask = 0;
	priv->uname = grp_alloc_create_data(&all, uname_len);
	memcpy((void *)priv->uname, uname, uname_len);
	if (fname_len != 0) {
		priv->fname = grp_alloc_create_data(&all, fname_len);
		memcpy((void *)priv->fname, fname, fname_len);
	} else {
		priv->fname = NULL;
	}
	assert(grp_alloc_size(&all) == 0);
	return priv;
}

void
box_lua_call_runtime_priv_free(void)
{
	if (user_rt_access == NULL)
		return;

	mh_int_t i;
	mh_foreach(user_rt_access, i) {
		free(mh_strnstrnptr_node(user_rt_access, i)->val);
	}
	mh_strnstrnptr_delete(user_rt_access);
	user_rt_access = NULL;
}

void
box_lua_call_runtime_priv_reset(enum lua_call_runtime_priv_source source)
{
	if (user_rt_access == NULL)
		return;

	mh_int_t i;
	mh_foreach(user_rt_access, i) {
		struct lua_call_runtime_priv *priv =
			mh_strnstrnptr_node(user_rt_access, i)->val;
		priv->source_mask &= ~(1U << source);
		if (priv->source_mask == 0) {
			mh_strnstrnptr_del_safe(user_rt_access, i, NULL);
			free(priv);
		}
	}
}

void
box_lua_call_runtime_priv_grant(const char *uname, uint32_t uname_len,
				const char *fname, uint32_t fname_len,
				enum lua_call_runtime_priv_source source)
{
	if (user_rt_access == NULL)
		user_rt_access = mh_strnstrnptr_new();

	uint32_t hash = mh_strnstrnptr_hash(uname, uname_len, fname, fname_len);
	struct mh_strnstrnptr_key_t access_key =
		{ uname, uname_len, fname, fname_len, hash };
	if (fname_len == 0)
		access_key.s2 = NULL;
	struct lua_call_runtime_priv *priv;
	mh_int_t pos = mh_strnstrnptr_find(user_rt_access, &access_key, NULL);
	if (pos != mh_end(user_rt_access)) {
		priv = mh_strnstrnptr_node(user_rt_access, pos)->val;
	} else {
		priv = lua_call_runtime_priv_new(uname, uname_len,
						 fname, fname_len);
		const struct mh_strnstrnptr_node_t access_node = {
			priv->uname, uname_len, priv->fname, fname_len, hash,
			priv,
		};
		mh_strnstrnptr_put(user_rt_access, &access_node, NULL, NULL);
	}
	priv->source_mask |= 1U << source;
}

bool
box_lua_call_runtime_priv_is_granted(const char *uname, uint32_t uname_len,
				     const char *fname, uint32_t fname_len)
{
	if (user_rt_access == NULL)
		return false;

	uint32_t universe_hash = mh_strnstrnptr_hash(uname, uname_len, NULL, 0);
	struct mh_strnstrnptr_key_t access_universe_key =
		{ uname, uname_len, NULL, 0, universe_hash };
	mh_int_t pos = mh_strnstrnptr_find(user_rt_access, &access_universe_key,
					   NULL);

	/* Check for universe access. Don't allow to call built-ins. */
	if (pos != mh_end(user_rt_access) &&
	    !tarantool_lua_is_builtin_global(fname, fname_len))
		return true;

	uint32_t hash = mh_strnstrnptr_hash(uname, uname_len, fname, fname_len);
	struct mh_strnstrnptr_key_t access_node =
		{ uname, uname_len, fname, fname_len, hash };
	pos = mh_strnstrnptr_find(user_rt_access, &access_node, NULL);
	if (pos == mh_end(user_rt_access))
		return false;
	return true;
}
