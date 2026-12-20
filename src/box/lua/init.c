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
#include "box/lua/init.h"

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#include "lib/core/fiber.h"
#include "lib/core/say.h"
#include "lib/core/mp_extension_types.h"

#include "lua/utils.h" /* luaT_error() */
#include "lua/trigger.h"
#include "lua/msgpack.h"
#include "lua/builtin_modcache.h"

#include "box/box.h"
#include "box/replication.h"
#include "box/txn.h"
#include "box/func.h"
#include "box/mp_error.h"
#include "box/mp_box_ctx.h"
#include "box/mp_tuple.h"
#include "box/tuple.h"

#include "box/lua/error.h"
#include "box/lua/tuple.h"
#include "box/lua/tuple_format.h"
#include "box/lua/call.h"
#include "box/lua/slab.h"
#include "box/lua/index.h"
#include "box/lua/space.h"
#include "box/lua/sequence.h"
#include "box/lua/read_view.h"
#include "box/lua/vector.h"
#include "box/lua/misc.h"
#include "box/lua/stat.h"
#include "box/lua/info.h"
#include "box/lua/ctl.h"
#include "box/lua/session.h"
#include "box/lua/net_box.h"
#include "box/lua/cfg.h"
#include "box/lua/xlog.h"
#include "box/lua/console.h"
#include "box/lua/lib.h"
#include "box/lua/tuple.h"
#include "box/lua/execute.h"
#include "box/lua/key_def.h"
#include "box/lua/merger.h"
#include "box/lua/watcher.h"
#include "box/lua/iproto.h"
#include "box/lua/trigger.h"
#include "box/lua/config/utils/expression_lexer.h"

#include "mpstream/mpstream.h"
#include "trivia/config.h"

#ifdef ENABLE_BOX_LUA_EXTRAS
#include "lua/extras.h"
#else
#define EXTRA_BOX_LUA_MODULES
static inline void
box_lua_extras_init(struct lua_State *L)
{
	(void)L;
}
#endif

static uint32_t CTID_STRUCT_TXN_SAVEPOINT_PTR = 0;

extern char session_lua[],
	tuple_lua[],
	tuple_format_lua[],
	key_def_lua[],
	box_utils_lua[],
	vector_lua[],
	schema_lua[],
	read_view_lua[],
	load_cfg_lua[],
	xlog_lua[],
#if ENABLE_FEEDBACK_DAEMON
	feedback_daemon_lua[],
#endif
	net_box_lua[],
	net_replicaset_lua[],
	internal_version_lua[],
	upgrade_lua[],
	console_lua[],
	merger_lua[],
	iproto_lua[],
	app_threads_lua[],
	ssl_certificate_lua[],
	healthcheck_lua[],
	healthcheck_defaults_lua[],
	checks_version_lua[],
	checks_lua[],
	backup_lua[],
	recovery_point_manager_lua[],
	metrics_api_lua[],
	metrics_cartridge_failover_lua[],
	metrics_cartridge_issues_lua[],
	metrics_cartridge_config_lua[],
	metrics_cfg_lua[],
	metrics_collectors_shared_lua[],
	metrics_collectors_counter_lua[],
	metrics_collectors_gauge_lua[],
	metrics_collectors_histogram_lua[],
	metrics_collectors_summary_lua[],
	metrics_const_lua[],
	metrics_http_middleware_lua[],
	metrics_lua[],
	metrics_plugins_graphite_lua[],
	metrics_plugins_prometheus_lua[],
	metrics_plugins_json_lua[],
	metrics_psutils_cpu_lua[],
	metrics_psutils_psutils_linux_lua[],
	metrics_quantile_lua[],
	metrics_registry_lua[],
	metrics_stash_lua[],
	metrics_tarantool_clock_lua[],
	metrics_tarantool_config_lua[],
	metrics_tarantool_cpu_lua[],
	metrics_tarantool_event_loop_lua[],
	metrics_tarantool_failover_lua[],
	metrics_tarantool_fibers_lua[],
	metrics_tarantool_info_lua[],
	metrics_tarantool_luajit_lua[],
	metrics_tarantool_memory_lua[],
	metrics_tarantool_memtx_lua[],
	metrics_tarantool_network_lua[],
	metrics_tarantool_operations_lua[],
	metrics_tarantool_replicas_lua[],
	metrics_tarantool_runtime_lua[],
	metrics_tarantool_schema_lua[],
	metrics_tarantool_slab_lua[],
	metrics_tarantool_spaces_lua[],
	metrics_tarantool_system_lua[],
	metrics_tarantool_vinyl_lua[],
	metrics_tarantool_lua[],
	metrics_utils_lua[],
	metrics_version_lua[],
	httpd_role_lua[],
	httpd_role_wrapper_lua[],
	metrics_export_role_lua[],
	/* {{{ config */
	config_applier_app_lua[],
	config_applier_autoexpel_lua[],
	config_applier_box_cfg_lua[],
	config_applier_runtime_priv_lua[],
	config_applier_session_settings_lua[],
	config_applier_compat_lua[],
	config_applier_connpool_lua[],
	config_applier_console_lua[],
	config_applier_credentials_lua[],
	config_applier_fiber_lua[],
	config_applier_metrics_export_lua[],
	config_applier_lua_lua[],
	config_applier_mkdir_lua[],
	config_applier_roles_lua[],
	config_applier_sharding_lua[],
	config_applier_box_status_lua[],
	config_cluster_config_lua[],
	config_descriptions_lua[],
	config_discriminators_lua[],
	config_validators_lua[],
	config_configdata_lua[],
	config_init_lua[],
	config_instance_config_lua[],
	config_source_env_lua[],
	config_source_file_lua[],
	config_utils_aboard_lua[],
	config_utils_expression_lua[],
	config_utils_file_lua[],
	config_utils_log_lua[],
	config_utils_odict_lua[],
	config_utils_schema_lua[],
	config_utils_snapshot_lua[],
	config_utils_tabulate_lua[],
	config_utils_textutils_lua[],
	config_utils_funcutils_lua[],
	config_utils_network_lua[],
	config_utils_metrics_lua[],
	config_utils_units_lua[],
	config_roles_rpm_backends_net_replicaset_lua[],
	config_roles_rpm_lua[],
	/* }}} config */

	connpool_lua[];

/**
 * List of box's built-in modules written using Lua.
 *
 * Each module is defined as a triplet:
 *
 * 1. A file name (without the .lua extension).
 *
 *    It is used for prepending error messages and filling
 *    debug.getinfo() information.
 * 2. A module name for require().
 *
 *    NULL means 'do not register as a module, just execute'.
 *    Such code shouldn't return any value.
 *
 *    Typical NULL usage: code that define functions in
 *    box or box.internal.
 * 3. A Lua source code of the module.
 */

/** List of modules available in all threads. */
static const char * const lua_sources_minimal[] = {
	"box/tuple", NULL, tuple_lua,
	"box/tuple_format", NULL, tuple_format_lua,
	"box/key_def", "key_def", key_def_lua,
	"box/merger", "merger", merger_lua,
	"box/utils", NULL, box_utils_lua,
	"box/vector", NULL, vector_lua,
	"box/iproto", "iproto", iproto_lua,
	"box/net_box", "net.box", net_box_lua,
	"box/net_replicaset", "internal.net.replicaset", net_replicaset_lua,
	"box/app_threads", "threads", app_threads_lua,
	"box/recovery_point_manager", NULL, recovery_point_manager_lua,
	"box/read_view", NULL, read_view_lua,
	/*
	 * To support tarantool-only types with checks, the module
	 * must be loaded after decimal and datetime lua modules
	 * and after box.tuple and box.error box modules. (Beware
	 * that it won't fail to load if modules not found since
	 * checks supports pure luajit and older tarantool versions).
	 * Module components order is important here.
	 */
	"third_party/checks/checks/version",
	"checks.version", checks_version_lua,
	"third_party/checks/checks", "checks", checks_lua,
	/*
	 * Metrics uses checks. Module components order is also important here
	 * (see https://github.com/tarantool/metrics/issues/433
	 * and https://github.com/tarantool/metrics/pull/434).
	 */
	"third_party/metrics/metrics/const",
	"metrics.const", metrics_const_lua,
	"third_party/metrics/metrics/registry",
	"metrics.registry", metrics_registry_lua,
	"third_party/metrics/metrics/quantile",
	"metrics.quantile", metrics_quantile_lua,
	"third_party/metrics/metrics/stash",
	"metrics.stash", metrics_stash_lua,
	"third_party/metrics/metrics/collectors/shared",
	"metrics.collectors.shared", metrics_collectors_shared_lua,
	"third_party/metrics/metrics/collectors/counter",
	"metrics.collectors.counter", metrics_collectors_counter_lua,
	"third_party/metrics/metrics/collectors/gauge",
	"metrics.collectors.gauge", metrics_collectors_gauge_lua,
	"third_party/metrics/metrics/collectors/histogram",
	"metrics.collectors.histogram", metrics_collectors_histogram_lua,
	"third_party/metrics/metrics/collectors/summary",
	"metrics.collectors.summary", metrics_collectors_summary_lua,
	"third_party/metrics/metrics/api", "metrics.api", metrics_api_lua,
	"third_party/metrics/metrics/utils",
	"metrics.utils", metrics_utils_lua,
	"third_party/metrics/metrics/http_middleware",
	"metrics.http_middleware", metrics_http_middleware_lua,
	"third_party/metrics/metrics/cartridge/failover",
	"metrics.cartridge.failover", metrics_cartridge_failover_lua,
	"third_party/metrics/metrics/cartridge/issues",
	"metrics.cartridge.issues", metrics_cartridge_issues_lua,
	"third_party/metrics/metrics/cartridge/config",
	"metrics.cartridge.config", metrics_cartridge_config_lua,
	"third_party/metrics/metrics/psutils/psutils_linux",
	"metrics.psutils.psutils_linux", metrics_psutils_psutils_linux_lua,
	"third_party/metrics/metrics/psutils/cpu",
	"metrics.psutils.cpu", metrics_psutils_cpu_lua,
	"third_party/metrics/metrics/tarantool/clock",
	"metrics.tarantool.clock", metrics_tarantool_clock_lua,
	"third_party/metrics/metrics/tarantool/config",
	"metrics.tarantool.config", metrics_tarantool_config_lua,
	"third_party/metrics/metrics/tarantool/cpu",
	"metrics.tarantool.cpu", metrics_tarantool_cpu_lua,
	"third_party/metrics/metrics/tarantool/event_loop",
	"metrics.tarantool.event_loop", metrics_tarantool_event_loop_lua,
	"third_party/metrics/metrics/tarantool/failover",
	"metrics.tarantool.failover", metrics_tarantool_failover_lua,
	"third_party/metrics/metrics/tarantool/fibers",
	"metrics.tarantool.fibers", metrics_tarantool_fibers_lua,
	"third_party/metrics/metrics/tarantool/info",
	"metrics.tarantool.info", metrics_tarantool_info_lua,
	"third_party/metrics/metrics/tarantool/luajit",
	"metrics.tarantool.luajit", metrics_tarantool_luajit_lua,
	"third_party/metrics/metrics/tarantool/memory",
	"metrics.tarantool.memory", metrics_tarantool_memory_lua,
	"third_party/metrics/metrics/tarantool/memtx",
	"metrics.tarantool.memtx", metrics_tarantool_memtx_lua,
	"third_party/metrics/metrics/tarantool/network",
	"metrics.tarantool.network", metrics_tarantool_network_lua,
	"third_party/metrics/metrics/tarantool/operations",
	"metrics.tarantool.operations", metrics_tarantool_operations_lua,
	"third_party/metrics/metrics/tarantool/replicas",
	"metrics.tarantool.replicas", metrics_tarantool_replicas_lua,
	"third_party/metrics/metrics/tarantool/runtime",
	"metrics.tarantool.runtime", metrics_tarantool_runtime_lua,
	"third_party/metrics/metrics/tarantool/schema",
	"metrics.tarantool.schema", metrics_tarantool_schema_lua,
	"third_party/metrics/metrics/tarantool/slab",
	"metrics.tarantool.slab", metrics_tarantool_slab_lua,
	"third_party/metrics/metrics/tarantool/spaces",
	"metrics.tarantool.spaces", metrics_tarantool_spaces_lua,
	"third_party/metrics/metrics/tarantool/system",
	"metrics.tarantool.system", metrics_tarantool_system_lua,
	"third_party/metrics/metrics/tarantool/vinyl",
	"metrics.tarantool.vinyl", metrics_tarantool_vinyl_lua,
	"third_party/metrics/metrics/tarantool",
	"metrics.tarantool", metrics_tarantool_lua,
	"third_party/metrics/metrics/version",
	"metrics.version", metrics_version_lua,
	"third_party/metrics/metrics/cfg", "metrics.cfg", metrics_cfg_lua,
	"third_party/metrics/metrics/init", "metrics", metrics_lua,
	"third_party/metrics/metrics/plugins/graphite",
	"metrics.plugins.graphite", metrics_plugins_graphite_lua,
	"third_party/metrics/metrics/plugins/prometheus",
	"metrics.plugins.prometheus", metrics_plugins_prometheus_lua,
	"third_party/metrics/metrics/plugins/json",
	"metrics.plugins.json", metrics_plugins_json_lua,
	NULL
};

/** List of modules available only in the main thread. */
static const char * const lua_sources_main[] = {
	"box/session", NULL, session_lua,
	"box/schema", NULL, schema_lua,
	"box/healthcheck", "internal.healthcheck", healthcheck_lua,
	"box/healthcheck_defaults", "internal.healthcheck.defaults",
	healthcheck_defaults_lua,
#if ENABLE_FEEDBACK_DAEMON
	/*
	 * It is important to initialize the daemon before
	 * load_cfg, because the latter picks up some values
	 * from the feedback daemon.
	 */
	"box/feedback_daemon", NULL, feedback_daemon_lua,
#endif
	"box/xlog", "xlog", xlog_lua,
	"box/version", NULL, internal_version_lua,
	"box/upgrade", NULL, upgrade_lua,
	"box/console", "console", console_lua,
	"box/backup", NULL, backup_lua,
	"third_party/http/roles/httpd", "internal.httpd_role", httpd_role_lua,
	"box/httpd_role", "roles.httpd", httpd_role_wrapper_lua,
	"third_party/metrics-export-role/roles/metrics-export",
	"roles.metrics-export", metrics_export_role_lua,

	"ssl_certificate", "internal.ssl_certificate", ssl_certificate_lua,

	/* {{{ config */

	/*
	 * The order is important: we should load base modules
	 * first and then load ones that use them. Otherwise the
	 * require() call fails.
	 *
	 * General speaking the order here is the following:
	 *
	 * - utility functions
	 * - parts of the general logic
	 * - configuration sources
	 * - configuration appliers
	 * - the entrypoint
	 * - config.storage role
	 */

	"config/utils/expression",
	"internal.config.utils.expression",
	config_utils_expression_lua,

	"config/utils/file",
	"internal.config.utils.file",
	config_utils_file_lua,

	"config/utils/log",
	"internal.config.utils.log",
	config_utils_log_lua,

	"config/utils/odict",
	"internal.config.utils.odict",
	config_utils_odict_lua,

	"config/utils/aboard",
	"internal.config.utils.aboard",
	config_utils_aboard_lua,

	"config/utils/funcutils",
	"internal.config.utils.funcutils",
	config_utils_funcutils_lua,

	"config/utils/units",
	"internal.config.utils.units",
	config_utils_units_lua,

	"config/utils/schema",
	"experimental.config.utils.schema",
	config_utils_schema_lua,

	"config/utils/tabulate",
	"internal.config.utils.tabulate",
	config_utils_tabulate_lua,

	"config/utils/textutils",
	"internal.config.utils.textutils",
	config_utils_textutils_lua,

	"config/utils/network",
	"internal.config.utils.network",
	config_utils_network_lua,

	"config/utils/metrics",
	"internal.config.utils.metrics",
	config_utils_metrics_lua,

	"config/descriptions",
	"internal.config.descriptions",
	config_descriptions_lua,

	"config/discriminators",
	"internal.config.discriminators",
	config_discriminators_lua,

	"config/validators",
	"internal.config.validators",
	config_validators_lua,

	"config/instance_config",
	"internal.config.instance_config",
	config_instance_config_lua,

	"config/utils/snapshot",
	"internal.config.utils.snapshot",
	config_utils_snapshot_lua,

	"config/cluster_config",
	"internal.config.cluster_config",
	config_cluster_config_lua,

	"config/configdata",
	"internal.config.configdata",
	config_configdata_lua,

	"config/source/env",
	"internal.config.source.env",
	config_source_env_lua,

	"config/source/file",
	"internal.config.source.file",
	config_source_file_lua,

	"config/applier/app",
	"internal.config.applier.app",
	config_applier_app_lua,

	"config/applier/autoexpel",
	"internal.config.applier.autoexpel",
	config_applier_autoexpel_lua,

	"config/applier/box_cfg",
	"internal.config.applier.box_cfg",
	config_applier_box_cfg_lua,

	"config/applier/compat",
	"internal.config.applier.compat",
	config_applier_compat_lua,

	"config/applier/connpool",
	"internal.config.applier.connpool",
	config_applier_connpool_lua,

	"config/applier/console",
	"internal.config.applier.console",
	config_applier_console_lua,

	"config/applier/runtime_priv",
	"internal.config.applier.runtime_priv",
	config_applier_runtime_priv_lua,

	"config/applier/session_settings",
	"internal.config.applier.session_settings",
	config_applier_session_settings_lua,

	"config/applier/credentials",
	"internal.config.applier.credentials",
	config_applier_credentials_lua,

	"config/applier/fiber",
	"internal.config.applier.fiber",
	config_applier_fiber_lua,

	"config/applier/metrics_export",
	"internal.config.applier.metrics_export",
	config_applier_metrics_export_lua,

	"config/applier/lua",
	"internal.config.applier.lua",
	config_applier_lua_lua,

	"config/applier/mkdir",
	"internal.config.applier.mkdir",
	config_applier_mkdir_lua,

	"config/applier/sharding",
	"internal.config.applier.sharding",
	config_applier_sharding_lua,

	"config/applier/roles",
	"internal.config.applier.roles",
	config_applier_roles_lua,

	"config/applier/box_status",
	"internal.config.applier.box_status",
	config_applier_box_status_lua,

	"config/roles/recovery-point-manager/backends/net-replicaset",
	"roles.recovery-point-manager.backends.net-replicaset",
	config_roles_rpm_backends_net_replicaset_lua,

	"config/roles/recovery-point-manager",
	"roles.recovery-point-manager",
	config_roles_rpm_lua,

	"config/init",
	"config",
	config_init_lua,

	/* }}} config */

	"connpool",
	"experimental.connpool",
	connpool_lua,

	EXTRA_BOX_LUA_MODULES

	/*
	 * box/load_cfg uses functions defined by the extra modules
	 * so it should be loaded after them.
	 */
	"box/load_cfg", NULL, load_cfg_lua,

	NULL
};

/* Load Lua modules from sources. */
static void
load_lua_sources(struct lua_State *L, const char * const *lua_sources);

static int
lbox_commit(lua_State *L)
{
	int top = lua_gettop(L);
	enum txn_commit_wait_mode wait_mode = TXN_COMMIT_WAIT_MODE_COMPLETE;
	if (top == 0)
		goto box_commit;
	if (lua_isnil(L, 1))
		goto box_commit;
	if (lua_type(L, 1) != LUA_TTABLE) {
		diag_set(IllegalParams, "options should be a table");
		return luaT_error(L);
	}
	lua_getfield(L, 1, "is_sync");
	if (!lua_isnil(L, -1)) {
		if (replication_mode_enabled) {
			diag_set(IllegalParams, "unexpected option 'is_sync'");
			return luaT_error(L);
		}
		if (!lua_isboolean(L, -1)) {
			diag_set(IllegalParams, "is_sync must be a boolean");
			return luaT_error(L);
		}
		bool is_sync = lua_toboolean(L, lua_gettop(L));
		if (!is_sync) {
			diag_set(IllegalParams, "is_sync can only be true");
			return luaT_error(L);
		}
		box_txn_make_sync();
	}
	lua_getfield(L, 1, "wait");
	if (!lua_isnil(L, -1)) {
		const char *wait_mode_str = lua_tostring(L, -1);
		if (wait_mode_str == NULL) {
			/* Nop. */
		} else if (strcmp(wait_mode_str, "complete") == 0) {
			/* Nop. */
		} else if (strcmp(wait_mode_str, "submit") == 0) {
			wait_mode = TXN_COMMIT_WAIT_MODE_SUBMIT;
		} else if (strcmp(wait_mode_str, "none") == 0) {
			wait_mode = TXN_COMMIT_WAIT_MODE_NONE;
		} else {
			diag_set(IllegalParams, "unknown 'wait' mode");
			return luaT_error(L);
		}
	}
box_commit:
	if (box_txn_commit_ex(wait_mode) != 0)
		return luaT_error(L);
	return 0;
}

static int
lbox_rollback(lua_State *L)
{
	(void)L;
	if (box_txn_rollback() != 0)
		return luaT_error(L);
	return 0;
}

/**
 * Extract <struct txn_savepoint *> from a cdata value on the Lua
 * stack.
 *
 * The function is a helper for extracting 'csavepoint' field from
 * a Lua table created using box.savepoint().
 */
static struct txn_savepoint *
luaT_check_txn_savepoint_cdata(struct lua_State *L, int idx)
{
	if (lua_type(L, idx) != LUA_TCDATA)
		return NULL;

	uint32_t cdata_type;
	struct txn_savepoint **svp_ptr = luaL_checkcdata(L, idx, &cdata_type);
	if (svp_ptr == NULL || cdata_type != CTID_STRUCT_TXN_SAVEPOINT_PTR)
		return NULL;
	return *svp_ptr;
}

/**
 * Extract a savepoint from the Lua stack.
 *
 * Expected a value that is created using box.savepoint():
 *
 * {
 *     csavepoint = <cdata<struct txn_savepoint *>>,
 *     txn_id = <cdata<int64_t>>,
 * }
 */
static struct txn_savepoint *
luaT_check_txn_savepoint(struct lua_State *L, int idx, int64_t *svp_txn_id_ptr)
{
	/* Verify passed value type. */
	if (lua_type(L, idx) != LUA_TTABLE)
		return NULL;

	/* Extract and verify csavepoint. */
	lua_getfield(L, idx, "csavepoint");
	struct txn_savepoint *svp = luaT_check_txn_savepoint_cdata(L, -1);
	lua_pop(L, 1);
	if (svp == NULL)
		return NULL;

	/* Extract and verify transaction id from savepoint. */
	lua_getfield(L, idx, "txn_id");
	int64_t svp_txn_id = luaL_toint64(L, -1);
	lua_pop(L, 1);
	if (svp_txn_id == 0)
		return NULL;
	*svp_txn_id_ptr = svp_txn_id;

	return svp;
}

/**
 * Rollback to a savepoint.
 *
 * At success push nothing to the Lua stack.
 *
 * At any error raise a Lua error.
 */
static int
lbox_rollback_to_savepoint(struct lua_State *L)
{
	int64_t svp_txn_id;
	struct txn_savepoint *svp;

	if (lua_gettop(L) != 1 ||
	    (svp = luaT_check_txn_savepoint(L, 1, &svp_txn_id)) == NULL) {
		diag_set(IllegalParams,
			 "Usage: box.rollback_to_savepoint(savepoint)");
		return luaT_error(L);
	}

	/*
	 * Verify that we're in a transaction and that it is the
	 * same transaction as one where the savepoint was
	 * created.
	 */
	struct txn *txn = in_txn();
	if (txn == NULL || svp_txn_id != txn->id) {
		diag_set(ClientError, ER_NO_SUCH_SAVEPOINT);
		return luaT_error(L);
	}

	/*
	 * All checks have been passed: try to rollback to the
	 * savepoint.
	 */
	int rc = box_txn_rollback_to_savepoint(svp);
	if (rc != 0)
		return luaT_error(L);

	return 0;
}

/**
 * Get a next txn statement from the current transaction. This is
 * a C closure and 2 upvalues should be available: first is a
 * transaction id, second is a previous statement. This function
 * works only inside on commit trigger of the concrete
 * transaction.
 * It takes two parameters according to Lua 'for' semantics: the
 * first is iterator (that here is nil and unused), the second is
 * key of iteration - here it is integer growing from 1 to
 * txn->n_rows.
 * It returns values with respect to Lua 'for' as well: the first
 * is the next key (previous + 1), the 2th - 4th are a statement
 * attributes: old tuple or nil, new tuple or nil, space id.
 */
static int
lbox_txn_iterator_next(struct lua_State *L)
{
	struct txn *txn = in_txn();
	int64_t txn_id = luaL_toint64(L, lua_upvalueindex(1));
	if (txn == NULL || txn->id != txn_id) {
		diag_set(ClientError, ER_CURSOR_NO_TRANSACTION);
		return luaT_error(L);
	}
	struct txn_stmt *stmt =
		(struct txn_stmt *) lua_topointer(L, lua_upvalueindex(2));
	if (stmt == NULL)
		return 0;
	while (stmt->row == NULL || stmt->type == IPROTO_NOP) {
		stmt = stailq_next_entry(stmt, next);
		if (stmt == NULL) {
			lua_pushnil(L);
			lua_replace(L, lua_upvalueindex(2));
			return 0;
		}
	}
	lua_pushinteger(L, lua_tointeger(L, 2) + 1);
	if (stmt->old_tuple != NULL)
		luaT_pushtuple(L, stmt->old_tuple);
	else
		lua_pushnil(L);
	if (stmt->new_tuple != NULL)
		luaT_pushtuple(L, stmt->new_tuple);
	else
		lua_pushnil(L);
	lua_pushinteger(L, space_id(stmt->space));
	/* Prepare a statement to the next call. */
	stmt = stailq_next_entry(stmt, next);
	lua_pushlightuserdata(L, stmt);
	lua_replace(L, lua_upvalueindex(2));
	return 4;
}

/**
 * Open an iterator over the transaction statements. This is a C closure and
 * 2 upvalues should be available: first is an id of the transaction to iterate
 * over, second is the first statement of the iteration.
 * It returns 3 values which can be used in Lua 'for': iterator
 * generator function, unused nil and the zero key.
 */
static int
lbox_txn_pairs(struct lua_State *L)
{
	int64_t txn_id = luaL_toint64(L, lua_upvalueindex(1));
	struct txn *txn = in_txn();
	struct txn_stmt *stmt;
	stmt = (struct txn_stmt *)lua_topointer(L, lua_upvalueindex(2));
	if (txn == NULL || txn->id != txn_id) {
		diag_set(ClientError, ER_CURSOR_NO_TRANSACTION);
		return luaT_error(L);
	}
	luaL_pushint64(L, txn_id);
	lua_pushlightuserdata(L, stmt);
	lua_pushcclosure(L, lbox_txn_iterator_next, 2);
	lua_pushnil(L);
	lua_pushinteger(L, 0);
	return 3;
}

/**
 * Push an argument for on_commit and on_rollback Lua triggers. The argument is
 * a function to open an iterator over the transaction statements.
 */
static int
lbox_push_txn(struct lua_State *L, void *event)
{
	struct txn *txn = in_txn();
	struct txn_stmt *stmt = (struct txn_stmt *)event;
	luaL_pushint64(L, txn->id);
	lua_pushlightuserdata(L, stmt);
	lua_pushcclosure(L, lbox_txn_pairs, 2);
	return 1;
}

/**
 * Update the transaction on_commit/rollback triggers.
 * @sa lbox_trigger_reset.
 */
#define LBOX_TXN_TRIGGER(name)                                                 \
static int                                                                     \
lbox_on_##name(struct lua_State *L) {                                          \
	struct txn *txn = in_txn();                                            \
	int top = lua_gettop(L);                                               \
	if (top > 3 || txn == NULL) {                                          \
		diag_set(IllegalParams, "Usage inside a transaction: "         \
			 "box.on_" #name "([new_function | nil, "              \
			 "[old_function | nil], [name | nil]])");              \
		return luaT_error(L);                                          \
	}                                                                      \
	txn_init_triggers(txn);                                                \
	return lbox_trigger_reset(L, 1, &txn->on_##name, lbox_push_txn, NULL); \
}

LBOX_TXN_TRIGGER(commit)
LBOX_TXN_TRIGGER(rollback)

static int
lbox_snapshot(struct lua_State *L)
{
	int ret = box_checkpoint();
	if (ret == 0) {
		lua_pushstring(L, "ok");
		return 1;
	}
	return luaT_error(L);
}

static int
lbox_backup_start(struct lua_State *L)
{
	if (box_check_configured() != 0)
		return luaT_error(L);
	int checkpoint_idx = 0;
	struct vclock from_vclock;
	double ttl = 0;
	vclock_clear(&from_vclock);
	if (lua_gettop(L) > 0) {
		if (lua_isnumber(L, 1)) {
			checkpoint_idx = lua_tonumber(L, 1);
			if (checkpoint_idx < 0) {
				diag_set(IllegalParams,
					 "invalid checkpoint index");
				return luaT_error(L);
			}
		} else if (lua_istable(L, 1)) {
			lua_getfield(L, 1, "from_vclock");
			if (!lua_isnil(L, -1) &&
			    !luaT_tovclock(L, -1, &from_vclock)) {
				diag_set(IllegalParams,
					 "invalid from_vclock");
				return luaT_error(L);
			}
			lua_pop(L, 1);
			lua_getfield(L, 1, "ttl");
			if (!lua_isnil(L, -1)) {
				if (!lua_isnumber(L, -1)) {
					diag_set(IllegalParams,
						 "invalid ttl");
					return luaT_error(L);
				}
				ttl = lua_tonumber(L, -1);
				if (ttl <= 0) {
					diag_set(IllegalParams,
						 "invalid ttl");
					return luaT_error(L);
				}
			}
			lua_pop(L, 1);
		} else {
			diag_set(IllegalParams,
				 "expected number or table as 1 argument");
			return luaT_error(L);
		}
	}
	if (box_backup_start(checkpoint_idx, &from_vclock, ttl) != 0)
		return luaT_error(L);

	lua_createtable(L, box_backup->file_count, 0);
	for (int i = 0; i < box_backup->file_count; i++) {
		lua_pushstring(L, box_backup->files[i]);
		lua_rawseti(L, -2, i + 1);
	}

	return 1;
}

static int
lbox_backup_stop(struct lua_State *L)
{
	if (box_check_configured() != 0)
		return luaT_error(L);
	box_backup_stop();
	return 0;
}

/**
 * Get info about backup in progress as table on stack. In case there
 * is no backup nil is returned.
 */
static int
lbox_backup_info(struct lua_State *L)
{
	struct box_backup *backup = box_backup;
	if (backup == NULL) {
		lua_pushnil(L);
		return 1;
	}

	lua_createtable(L, 0, 4);

	lua_createtable(L, backup->file_count, 0);
	for (int i = 0; i < backup->file_count; i++) {
		lua_pushstring(L, backup->files[i]);
		lua_rawseti(L, -2, i + 1);
	}
	lua_setfield(L, -2, "files");

	luaT_pushvclock(L, &backup->vclock);
	lua_setfield(L, -2, "vclock");

	if (vclock_is_set(&backup->prev_vclock)) {
		luaT_pushvclock(L, &backup->prev_vclock);
		lua_setfield(L, -2, "prev_vclock");
		lua_pushstring(L, "incremental");
		lua_setfield(L, -2, "type");
	} else {
		luaT_pushvclock(L, &backup->checkpoint_vclock);
		lua_setfield(L, -2, "checkpoint_vclock");
		lua_pushstring(L, "full");
		lua_setfield(L, -2, "type");
	}

	if (backup->ttl != TIMEOUT_INFINITY) {
		lua_pushnumber(L, backup->start_time + backup->ttl);
		lua_setfield(L, -2, "expires_at");
	}

	return 1;
}

/**
 * Create recovery point. Arguments: name.
 */
static int
lbox_recovery_point_create(struct lua_State *L)
{
	const char *label = NULL;
	if (lua_gettop(L) != 0) {
		if (!lua_istable(L, 1)) {
			diag_set(IllegalParams, "expected table as 1 argument");
			luaT_error(L);
		}
		lua_getfield(L, 1, "label");
		if (!lua_isnil(L, -1)) {
			label = lua_tostring(L, -1);
			if (label == NULL) {
				diag_set(IllegalParams,
					 "label option should be string");
				luaT_error(L);
			}
		}
		lua_pop(L, 1);
	}

	struct recovery_point point;
	if (box_recovery_point_create(label, &point) != 0)
		return luaT_error(L);

	lua_createtable(L, /*narray=*/0, /*nrec=*/4);
	lua_pushnumber(L, (double)point.timestamp / 1e9);
	lua_setfield(L, -2, "timestamp");
	lua_pushinteger(L, instance_id);
	lua_setfield(L, -2, "replica_id");
	luaL_pushuint64(L, point.lsn);
	lua_setfield(L, -2, "lsn");
	if (label != NULL) {
		lua_pushstring(L, label);
		lua_setfield(L, -2, "label");
	}

	return 1;
}

static const struct luaL_Reg boxlib[] = {
	{"commit", lbox_commit},
	{"rollback", lbox_rollback},
	{"on_commit", lbox_on_commit},
	{"on_rollback", lbox_on_rollback},
	{"snapshot", lbox_snapshot},
	{"rollback_to_savepoint", lbox_rollback_to_savepoint},
	{NULL, NULL}
};

static const struct luaL_Reg boxlib_backup[] = {
	{"start", lbox_backup_start},
	{"stop", lbox_backup_stop},
	{NULL, NULL}
};

static const struct luaL_Reg boxlib_internal[] = {
	{"backup_info", lbox_backup_info},
	{"recovery_point_create", lbox_recovery_point_create},
	{"vector_search", lbox_vector_search},
	{NULL, NULL}
};

/**
 * A MsgPack extensions handler, for types defined in box. The return value
 * indicates encoding success.
 */
static bool
luamp_encode_extension_box(struct lua_State *L, struct luaL_serializer *cfg,
			   struct mpstream *stream, int idx,
			   struct mp_ctx *base, enum mp_type *type)
{
	(void)cfg;
	struct tuple *tuple = luaT_istuple(L, idx);
	if (tuple != NULL) {
		if (base != NULL) {
			struct mp_box_ctx *ctx = mp_box_ctx_check(base);
			tuple_to_mpstream_as_ext(tuple, stream);
			tuple_format_map_add_format(&ctx->tuple_format_map,
						    tuple->format_id);
			*type = MP_EXT;
		} else {
			tuple_to_mpstream(tuple, stream);
			*type = MP_ARRAY;
		}
		return true;
	}
	struct error *err = luaL_iserror(L, idx);
	if (err != NULL) {
		error_to_mpstream(err, stream);
		*type = MP_EXT;
		return true;
	}
	return false;
}

/**
 * A MsgPack extensions handler that supports box extensions decode.
 */
static void
luamp_decode_extension_box(struct lua_State *L, struct luaL_serializer *cfg,
			   const char **data, struct mp_ctx *ctx)
{
	(void)cfg;
	assert(mp_typeof(**data) == MP_EXT);
	int8_t ext_type;
	uint32_t len = mp_decode_extl(data, &ext_type);
	switch (ext_type) {
	case MP_ERROR: {
		struct error *err = error_unpack(data, len);
		if (err == NULL) {
			diag_set(IllegalParams,
				 "Can not parse an error from MsgPack");
			luaT_error(L);
		}
		luaT_pusherror(L, err);
		break;
	}
	case MP_TUPLE: {
		struct tuple *tuple;
		if (ctx == NULL) {
			tuple = tuple_unpack_without_format(data);
		} else {
			struct tuple_format_map *tuple_format_map =
				&mp_box_ctx_check(ctx)->tuple_format_map;
			tuple = tuple_unpack(data, tuple_format_map);
		}
		if (tuple == NULL)
			goto tuple_err;
		luaT_pushtuple(L, tuple);
		break;
tuple_err:
		diag_set(IllegalParams, "Can not parse a tuple from MsgPack");
		luaT_error(L);
		break;
	}
	default:
		diag_set(IllegalParams,
			 "Unsupported MsgPack extension type: %d", ext_type);
		luaT_error(L);
	}
}

void
box_lua_init_minimal(struct lua_State *L)
{
	box_lua_error_init(L);
	box_lua_tuple_format_init(L);
	box_lua_tuple_init(L);
	box_lua_call_init(L);
	box_lua_iproto_init(L);
	box_lua_trigger_init(L);
	box_lua_read_view_init(L);

	luaopen_key_def(L);
	lua_pop(L, 1);
	luaopen_merger(L);
	lua_pop(L, 1);
	luaopen_net_box(L);
	lua_pop(L, 1);

	load_lua_sources(L, lua_sources_minimal);

	luaT_module_alias(L, "threads", "experimental.threads");

	assert(lua_gettop(L) == 0);
}

void
box_lua_init(struct lua_State *L)
{
	assert(cord_is_main());

	luaL_cdef(L, "struct txn_savepoint;");
	CTID_STRUCT_TXN_SAVEPOINT_PTR = luaL_ctypeid(L,
						     "struct txn_savepoint*");

	/*
	 * Create a table and expose it as require('box') and
	 * as _G.box.
	 */
	luaT_newmodule(L, "box", boxlib);
	lua_setfield(L, LUA_GLOBALSINDEX, "box");

	/* box.backup = {<...>} */
	luaL_findtable(L, LUA_GLOBALSINDEX, "box.backup", 0);
	luaL_setfuncs(L, boxlib_backup, 0);
	lua_pop(L, 1);

	/* box.internal = {<...>} */
	luaL_findtable(L, LUA_GLOBALSINDEX, "box.internal", 0);
	luaL_setfuncs(L, boxlib_internal, 0);
	lua_pop(L, 1);

	box_lua_init_minimal(L);

	box_lua_errinj_init(L);
	box_lua_cfg_init(L);
	box_lua_lib_init(L);
	box_lua_slab_init(L);
	box_lua_index_init(L);
	box_lua_space_init(L);
	box_lua_sequence_init(L);
	box_lua_misc_init(L);
	box_lua_info_init(L);
	box_lua_stat_init(L);
	box_lua_ctl_init(L);
	box_lua_session_init(L);
	box_lua_xlog_init(L);
	box_lua_sql_init(L);
	box_lua_watcher_init(L);
	box_lua_expression_lexer_init(L);
	box_lua_extras_init(L);

	tarantool_lua_console_init(L);
	lua_pop(L, 1);

	luamp_set_encode_extension(luamp_encode_extension_box);
	luamp_set_decode_extension(luamp_decode_extension_box);

	load_lua_sources(L, lua_sources_main);

	assert(lua_gettop(L) == 0);
};

static void
load_lua_sources(struct lua_State *L, const char *const *lua_sources)
{
	for (const char * const *s = lua_sources; *s; s += 3) {
		const char *modfile_raw = *s;
		const char *modname = *(s + 1);
		const char *modsrc = *(s + 2);

		const char *modfile = lua_pushfstring(L,
			"@builtin/%s.lua", modfile_raw);
		if (luaL_loadbuffer(L, modsrc, strlen(modsrc), modfile) != 0 ||
		    lua_pcall(L, 0, 1, 0) != 0)
			panic("Error loading Lua module %s...: %s",
			      modname != NULL ? modname : modfile,
			      lua_tostring(L, -1));

		/*
		 * Register a built-in module if the module name
		 * is provided. Otherwise ensure that no value is
		 * returned.
		 */
		if (modname == NULL) {
			assert(lua_isnil(L, -1));
			lua_pop(L, 1);
		} else {
			luaT_setmodule(L, modname);
		}

		lua_pop(L, 1); /* modfile */

		/*
		 * TODO: Use a module name (as written in a
		 * require() call) as the
		 * tarantool.debug.getsources() parameter.
		 *
		 * For example, "net.box" instead of
		 * "box/net_box".
		 */
		if (cord_is_main())
			builtin_modcache_put(modfile_raw, modsrc);
	}
}

void
box_lua_free(void)
{
	assert(cord_is_main());
	box_lua_space_free();
}
