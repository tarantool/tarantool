-- tags: parallel

local checks = require('checks')
local fio = require('fio')
local netbox = require('net.box')
local t = require('luatest')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')
local log = require('log')
local yaml = require('yaml')
local json = require('json')
local helpers = require('luatest.helpers')
local uri = require('uri')
local clock = require('clock')
local fiber = require('fiber')

-- {{{ Common test config.

local want_to_skip = {
    test_net_box_conn = false,
    test_net_box_conn_inplace_cert_rotation = false,
    test_replication_ssl_reconfig = false,
    test_replication_and_connpool_ssl_reconfig = false,
}

-- Common per test config.
local test_cfg = {
    test_net_box_conn = {
        debug_log_conf = false,
        debug_log_net_box = false,
    },
    test_replication_ssl_reconfig = {
        debug_log_conf = false,
        debug_log_net_box = false,
        -- 'all' | 'peer' (reduced) | 'none'
        debug_log_repl_info = 'none',
    },
    test_replication_and_connpool_ssl_reconfig = {
        -- 'repl' | 'connpool' | any = all.
        mode = 'all',
        --
        debug_log_conf = false,
        debug_log_net_box = false,
        -- 'all' | 'peer' (reduced) | 'none'
        debug_log_repl_info = 'none',
        debug_log_call_info = false,
        debug_dump_conf = false,
    },
}

-- }}} Common test config.

-- {{{ Configure Lua search path

-- Determine Tarantool CE and Tarantool EE source directories.
local test_suite_dir = debug.__dir__
local project_dir = fio.dirname(fio.dirname(test_suite_dir))
local tarantool_ce_dir
local tarantool_ee_dir
if fio.path.exists(fio.pathjoin(project_dir, 'src/lua/etcd-client')) then
    -- ./tarantool/src/tarantool $(which luatest) -v \
    --     tarantool/test/enterprise-luatest/config_etcd_test.lua
    tarantool_ce_dir = fio.pathjoin(project_dir, 'tarantool')
    tarantool_ee_dir = project_dir
else
    -- (cd tarantool; ./src/tarantool $(which luatest) -v \
    --     test/enterprise-luatest/config_etcd_test.lua)
    tarantool_ce_dir = project_dir
    tarantool_ee_dir = fio.dirname(project_dir)
end

-- Add module search paths for testing helpers from Tarantool CE
-- and Tarantool EE.
package.path = table.concat({
    ('%s/?.lua'):format(tarantool_ce_dir),
    ('%s/?/init.lua'):format(tarantool_ce_dir),
    ('%s/?.lua'):format(tarantool_ee_dir),
    ('%s/?/init.lua'):format(tarantool_ee_dir),
    ('%s/src/lua/?.lua'):format(tarantool_ee_dir),
    ('%s/src/lua/?/init.lua'):format(tarantool_ee_dir),
    ('%s/?.lua'):format(test_suite_dir),
    package.path,
}, ';')

-- }}} Configure Lua search path

local utils = require('ssl_config_test_utils')

local CERT_DIR = fio.pathjoin(fio.abspath(os.getenv('SOURCEDIR') or '.'),
                              'test/ssl_cert')
local CA1_FILE = fio.pathjoin(CERT_DIR, 'ca.crt')
local CA1_SERVER1_CERT_FILE = fio.pathjoin(CERT_DIR, 'server.crt')
local CA1_SERVER1_KEY_FILE = fio.pathjoin(CERT_DIR, 'server.key')
local CA1_SERVER2_CERT_FILE = fio.pathjoin(CERT_DIR, 'server_2.crt')
local CA1_SERVER2_KEY_FILE = fio.pathjoin(CERT_DIR, 'server_2.key')
local CA1_SERVER3_CERT_FILE = fio.pathjoin(CERT_DIR, 'server_3.crt')
local CA1_SERVER3_KEY_FILE = fio.pathjoin(CERT_DIR, 'server_3.key')
local CA1_CLIENT1_CERT_FILE = fio.pathjoin(CERT_DIR, 'client.crt')
local CA1_CLIENT1_KEY_FILE = fio.pathjoin(CERT_DIR, 'client.key')
local CA1_CLIENT2_CERT_FILE = fio.pathjoin(CERT_DIR, 'client_2.crt')
local CA1_CLIENT2_KEY_FILE = fio.pathjoin(CERT_DIR, 'client_2.key')
local CA2_FILE = fio.pathjoin(CERT_DIR, 'ca2.crt')
local CA2_SERVER1_CERT_FILE = fio.pathjoin(CERT_DIR, 'server2.crt')
local CA2_SERVER1_KEY_FILE = fio.pathjoin(CERT_DIR, 'server2.key')
local CA2_SERVER2_CERT_FILE = fio.pathjoin(CERT_DIR, 'server2_2.crt')
local CA2_SERVER2_KEY_FILE = fio.pathjoin(CERT_DIR, 'server2_2.key')
local CA2_SERVER3_CERT_FILE = fio.pathjoin(CERT_DIR, 'server2_3.crt')
local CA2_SERVER3_KEY_FILE = fio.pathjoin(CERT_DIR, 'server2_3.key')
local CA2_CLIENT1_CERT_FILE = fio.pathjoin(CERT_DIR, 'client2.crt')
local CA2_CLIENT1_KEY_FILE = fio.pathjoin(CERT_DIR, 'client2.key')
local CA2_CLIENT2_CERT_FILE = fio.pathjoin(CERT_DIR, 'client2_2.crt')
local CA2_CLIENT2_KEY_FILE = fio.pathjoin(CERT_DIR, 'client2_2.key')

local CIPHERS1 = 'AES128-SHA'
local CIPHERS2 = 'AES256-SHA'

local CERTS = {}
CERTS.NC_CA1_S1 = {
    ssl_key = CA1_SERVER1_KEY_FILE,
    ssl_cert = CA1_SERVER1_CERT_FILE,
}
CERTS.NC_CA1_S1_H1 = {
    ssl_key = CA1_SERVER1_KEY_FILE,
    ssl_cert = CA1_SERVER1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.NC_CA1_S1_H2 = {
    ssl_key = CA1_SERVER1_KEY_FILE,
    ssl_cert = CA1_SERVER1_CERT_FILE,
    ssl_ciphers = CIPHERS2,
}
CERTS.NC_CA1_S2 = {
    ssl_key = CA1_SERVER2_KEY_FILE,
    ssl_cert = CA1_SERVER2_CERT_FILE,
}
CERTS.NC_CA1_S3 = {
    ssl_key = CA1_SERVER3_KEY_FILE,
    ssl_cert = CA1_SERVER3_CERT_FILE,
}
CERTS.NC_CA1_C1 = {
    ssl_key = CA1_CLIENT1_KEY_FILE,
    ssl_cert = CA1_CLIENT1_CERT_FILE,
}
CERTS.NC_CA1_C1_H1 = {
    ssl_key = CA1_CLIENT1_KEY_FILE,
    ssl_cert = CA1_CLIENT1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.NC_CA1_C1_H2 = {
    ssl_key = CA1_CLIENT1_KEY_FILE,
    ssl_cert = CA1_CLIENT1_CERT_FILE,
    ssl_ciphers = CIPHERS2,
}
CERTS.NC_CA2_S1 = {
    ssl_key = CA2_SERVER1_KEY_FILE,
    ssl_cert = CA2_SERVER1_CERT_FILE,
}
CERTS.NC_CA2_S1_H1 = {
    ssl_key = CA2_SERVER1_KEY_FILE,
    ssl_cert = CA2_SERVER1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.NC_CA2_S1_H2 = {
    ssl_key = CA2_SERVER1_KEY_FILE,
    ssl_cert = CA2_SERVER1_CERT_FILE,
    ssl_ciphers = CIPHERS2,
}
CERTS.NC_CA2_C1 = {
    ssl_key = CA2_CLIENT1_KEY_FILE,
    ssl_cert = CA2_CLIENT1_CERT_FILE,
}
CERTS.NC_CA2_C1_H1 = {
    ssl_key = CA2_CLIENT1_KEY_FILE,
    ssl_cert = CA2_CLIENT1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.NC_CA2_C1_H2 = {
    ssl_key = CA2_CLIENT1_KEY_FILE,
    ssl_cert = CA2_CLIENT1_CERT_FILE,
    ssl_ciphers = CIPHERS2,
}
-- CA1.
CERTS.CA1_S1 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_SERVER1_KEY_FILE,
    ssl_cert = CA1_SERVER1_CERT_FILE,
}
CERTS.CA1_S2 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_SERVER2_KEY_FILE,
    ssl_cert = CA1_SERVER2_CERT_FILE,
}
CERTS.CA1_S3 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_SERVER3_KEY_FILE,
    ssl_cert = CA1_SERVER3_CERT_FILE,
}
CERTS.CA1_C1 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_CLIENT1_KEY_FILE,
    ssl_cert = CA1_CLIENT1_CERT_FILE,
}
CERTS.CA1_C2 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_CLIENT2_KEY_FILE,
    ssl_cert = CA1_CLIENT2_CERT_FILE,
}
-- CA2.
CERTS.CA2_S1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER1_KEY_FILE,
    ssl_cert = CA2_SERVER1_CERT_FILE,
}
CERTS.CA2_S1_H1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER1_KEY_FILE,
    ssl_cert = CA2_SERVER1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.CA2_S2 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER2_KEY_FILE,
    ssl_cert = CA2_SERVER2_CERT_FILE,
}
CERTS.CA2_S2_H1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER2_KEY_FILE,
    ssl_cert = CA2_SERVER2_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.CA2_S3 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER3_KEY_FILE,
    ssl_cert = CA2_SERVER3_CERT_FILE,
}
CERTS.CA2_S3_H1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_SERVER3_KEY_FILE,
    ssl_cert = CA2_SERVER3_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.CA2_C1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_CLIENT1_KEY_FILE,
    ssl_cert = CA2_CLIENT1_CERT_FILE,
}
CERTS.CA2_C1_H1 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_CLIENT1_KEY_FILE,
    ssl_cert = CA2_CLIENT1_CERT_FILE,
    ssl_ciphers = CIPHERS1,
}
CERTS.CA2_C2 = {
    ca_file = CA2_FILE,
    ssl_key = CA2_CLIENT2_KEY_FILE,
    ssl_cert = CA2_CLIENT2_CERT_FILE,
}

local COMMON_URI = 'unix/:./{{ instance_name }}.iproto'
local PLAIN_SOCK = {
    uri = COMMON_URI
}
local SSL_SOCK = {
    uri = COMMON_URI,
    params = {transport = 'ssl'},
}

-- {{{ Cluster helpers section.

-- Returns done_tm() function.
local function start_tm(msg)
    checks('string')
    log.info('(%s): %s', utils.get_caller_loc(1), msg)
    local t0 = clock.monotonic64()
    return function()
        local t1 = clock.monotonic64()
        log.info('(%s): Done %q in %dms', utils.get_caller_loc(1),
            msg, tonumber(t1 - t0)/1.0E6)
    end
end

local function cluster_config_base(opts)
    checks('?table')
    opts = opts or {}
    local instances = opts.instances or {'i1'}
    local main_i = instances[1]

    local c = cbuilder:new(nil) -- start from cbuilder base_config
        :set_global_option('iproto.listen', {PLAIN_SOCK})
        -- Corresponding tests explicitly drop stale connections
        -- or enable this option for the cluster.
        :set_global_option('iproto.drop_stale_connections', false)
    for _, i in ipairs(instances) do
        c:add_instance(i, {})
    end
    c:set_replicaset_option('replication.bootstrap_strategy', 'config')
    c:set_replicaset_option('bootstrap_leader', main_i)
    c:set_replicaset_option('replication.failover', 'manual')
    c:set_replicaset_option('leader', main_i)
    -- Reduced timeout is enough for tests and it make them quickly.
    c:set_replicaset_option('replication.connect_timeout', 10)
    if opts.election then
        c:set_replicaset_option('replication.failover', 'election')
        c:set_replicaset_option('leader', nil)
    end
    if opts.json_logs then
        c:set_global_option('log.format', 'json')
    end
    if opts.log_level then
        c:set_global_option('log.level', opts.log_level)
    end

    return c:config()
end

local function cluster_new(cfg, opts)
    checks('table', '?table')
    opts = opts or {}
    local server_opts = opts.server_opts or {}

    local cl = cluster:new(cfg, server_opts)
    cl.test = {
        -- Log cluster servers.net_box after reconnecting
        -- in cluster_wait_until_ready.
        debug_log_net_box = opts.debug_log_net_box or false,
        -- Log cluster config after creation or reloading.
        debug_log_conf = opts.debug_log_conf or false,
    }
    cl.test.state = {}

    if cl.test.debug_log_conf then
        log.info("new cluster conf:\n%s", yaml.encode(cfg))
    end
    return cl
end

-- Returns server's URI in a table form with given opts.
-- opts = nil -- use server opts.
-- opts = {transport} -- apply transport only.
-- opts = {transport, ssl_params} -- apply transport and ssl_params.
-- opts = {ssl_params} -- apply ssl_params and transport = 'ssl'.
local function server_net_box_uri_with_opts(server, opts)
    checks('table', {
        -- Transport.
        [1] = '?string',
        -- SSL opts:
        ca_file = '?string',
        ssl_key = '?string',
        ssl_cert = '?string',
        ssl_ciphers = '?string',
    })
    local uri = {}
    if type(server.net_box_uri) == 'table' then
        uri.uri = server.net_box_uri.uri
        uri.params = server.net_box_uri.params
    elseif type(server.net_box_uri) == 'string' then
        uri.uri = server.net_box_uri
    else
        error("expect table or string in server.net_box_uri, got "..
              type(server.net_box_uri))
    end

    if opts ~= nil then
        local has_ssl_opts = opts.ca_file ~= nil or
            opts.ssl_key ~= nil or opts.ssl_cert ~= nil or
            opts.ssl_ciphers ~= nil
        uri.params = {
            transport = opts[1] or (has_ssl_opts and 'ssl' or nil),
            ssl_ca_file = opts.ca_file,
            ssl_key_file = opts.ssl_key,
            ssl_cert_file = opts.ssl_cert,
            ssl_ciphers = opts.ssl_ciphers,
        }
    end

    return uri
end

local function server_net_box_creds_with_opts(server, opts)
    checks('table', '?table')
    opts = opts or {}
    local sc = server.net_box_credentials
    local creds = {
        user = opts.user or sc.user,
        password = opts.password or sc.password,
    }
    return creds
end

-- Setup net.box connection for luatest server helper object.
-- It's the connection from tarantool instance running luatests
-- to tarantool instance running the server.
local function server_set_net_box_opts(server, opts)
    checks('table', '?table')
    server.net_box_uri = server_net_box_uri_with_opts(server, opts)
end

local function cluster_zero_net_box(cluster, do_reconnect)
    checks('table', '?boolean')
    cluster:each(function(server)
        server.net_box = nil
        if do_reconnect then server:connect_net_box() end
    end)
end

local function cluster_set_net_box_opts(cluster, opts)
    checks('table', '?table')
    cluster:each(function(server) server_set_net_box_opts(server, opts) end)
end

local function cluster_log_net_box(cluster, msg, level)
    checks('table', '?string', '?number')
    msg = msg or ''
    level = level or 0
    local loc = utils.get_caller_loc(1 + level)
    cluster:each(function(server)
        log.info("%s: server %s(%s):%s\n%s",
            loc, server.alias, tostring(server), msg,
            yaml.encode({
                net_box_addr = server.net_box and
                    tostring(server.net_box) or nil,
                net_box_uri = server.net_box_uri,
                net_box = server.net_box,
                net_box_creds = server.net_box_credentials,
        }))
    end)
end

-- server.net_box is created by wait_until_ready() fn.
local function cluster_wait_until_ready(cluster, level)
    checks('table', '?number')
    level = level or 0
    if cluster.test.debug_log_net_box then
        cluster_log_net_box(cluster, 'connecting', 1 + level)
    end
    cluster:each(function(server) server:wait_until_ready() end)
    if cluster.test.debug_log_net_box then
        cluster_log_net_box(cluster, 'connected', 1 + level)
    end
end

-- Returns nil on success, or a table of errors per instance.
---@return nil | table<string, any>
local function cluster_reload(cluster, new_config, net_box_conn_opts,
    reconnect_on_error)
    checks('table', '?table', '?table', '?boolean')
    -- Cluster:reload() doesn't support erroneous reloading for all instances
    -- and can't emulate centralized config storage in such a case.
    -- Also, Cluster lacks a method to write the config file, so the test
    -- first tries to write and apply via reload(), then manually reloads
    -- each instance on error.
    local ok, _, errors
    ok, _ = pcall(cluster.reload, cluster, new_config)
    assert(ok or net_box_conn_opts == nil,
        'if the test expects the reload to fail,' ..
        ' it may not pass new connection options')
    if not ok then
        -- When an error is raised by the `iproto.listen` option applier,
        -- the rollback to its old value is executed. After a successful
        -- rollback, new listen sockets have no clients.
        -- **The corner case**. The test runs inside Docker on a MacOS
        -- host with (Ubuntu) Linux. The Unix socket path is on a host
        -- directory mounted via VirtioFS.
        -- In this case the unlinking/rebinding of the Unix socket after
        -- the second failure fails with EOPNOTSUPP 'Operation not supported'.
        -- A client connection to the socket beforehand avoids this.
        if reconnect_on_error then cluster_zero_net_box(cluster, true) end
        -- Reload instances and collect errors.
        errors = {}
        cluster:each(function(iserver)
            local ok2, err2
            ok2, err2 = iserver:exec(function()
                local cfg = require('config')
                local ok3, err3 = pcall(cfg.reload, cfg)
                return ok3, err3
            end)
            if not ok2 then
                assert(err2 ~= nil)
                errors[iserver.alias] = err2
            end
        end)
    end
    if cluster.test.debug_log_conf then
        log.info("cluster conf reloaded:\nerrors:\n%sconfig:\n%s",
            yaml.encode(errors), yaml.encode(new_config))
    end
    -- Reconnect with the new listen URI and wait for readiness
    -- on a successful reload.
    if net_box_conn_opts ~= nil then
        cluster_zero_net_box(cluster)
        cluster_set_net_box_opts(cluster, net_box_conn_opts)
        cluster_wait_until_ready(cluster, 1)
    end
    return errors
end

local function cluster_add_package_path(cl, path)
    checks('table', 'string')
    log.info("cluster_add_package_path: %s", path)
    cl:each(function (server)
        server:exec(function(p)
            package.path = p..';'..package.path
        end, {path})
    end)
end

local function cluster_error_injection_set(cl, key, val)
    checks('table', 'string', 'boolean|number')
    log.info("cluster_error_injection_set: %s=%s", key, val)
    cl:each(function (server)
        server:exec(function(k, v)
            box.error.injection.set(k, v)
        end, {key, val})
    end)
end

local function cluster_collect_instances(cl)
    checks('table')
    local instances = {}
    cl:each(function (server) table.insert(instances, server.alias) end)
    return instances
end

local function cluster_servers_dump_config(cl)
    checks('table')
    cl:each(function(server)
        server:exec(function(alias)
            local log = require('log')
            local yaml = require('yaml')
            local config = require('config')
            log.info("%s.config():\n%s", alias, yaml.encode(config:get()))
        end, {server.alias})
    end)
end

local function cluster_test_state_update_leader(cl)
    checks('table')
    local cc = cl:config()
    local rs1 = cc.groups['group-001'].replicasets['replicaset-001']
    local failover = rs1.replication.failover
    if failover == 'manual' then
        cl.test.state.leader = rs1.leader or '???1'
    elseif failover == 'election' then
        local alias1, _ = next(rs1.instances)
        local election = cl[alias1]:exec(function ()
            return box.info.election
        end)
        cl.test.state.leader = election.leader_name or '???2'
    else
        cl.test.state.leader = '???3'
    end
end

--- Wait until every node is connected to every other node in the replica set.
--- Updates cluster.test.state.leader.
--
-- @tab[opt] opts Table with the entries listed below. (optional)
-- @number[opt] opts.timeout Timeout in seconds to wait for full mesh.
--   Defaults to 60.
-- @number[opt] opts.delay Delay in seconds between attempts to check full mesh.
--   Defaults to 0.1.
-- function ReplicaSet:wait_for_fullmesh(opts)
local function cluster_wait_for_fullmesh(cl, opts)
    checks('table', {timeout = '?number', delay = '?number'})
    if not opts then opts = {} end
    local config = {timeout = opts.timeout or 60, delay = opts.delay or 0.1}
    local instances = cluster_collect_instances(cl)
    -- The replication may be reconnected in background after a reload.
    helpers.retrying(config, function()
        cl:each(function(server)
            t.assert(server:exec(function()
                local name = 'config.box_cfg.replication_reconnect'
                for _, f in pairs(require('fiber').info()) do
                    if f.name == name then
                        return false
                    end
                end
                return true
            end))
        end)
    end)
    helpers.retrying(config, function(cluster, instances)
        for _, server1_alias in ipairs(instances) do
            for _, server2_alias in ipairs(instances) do
                if server1_alias ~= server2_alias then
                    local server1 = cluster[server1_alias]
                    local server2 = cluster[server2_alias]
                    local server1_id = server1:get_instance_id()
                    local server2_id = server2:get_instance_id()
                    if server1_id ~= server2_id then
                        server1:assert_follows_upstream(server2_id)
                    else
                        -- If IDs are equal, nodes are anonymous replicas and
                        -- not registered yet. Raise an error to retry checking
                        -- full mesh again.
                        error()
                    end
                end
            end
        end
    end, cl, instances)

    cluster_test_state_update_leader(cl)
    log.info('Full mesh is ready in cluster %s leader is %s',
        json.encode(instances), cl.test.state.leader)
end

local function cluster_close_net_box_conns(cl, stored_to)
    checks('table', 'string')
    if cl[stored_to] == nil then
        return
    end

    for _, v in pairs(cl[stored_to]) do
        v:close()
    end
    cl[stored_to] = nil
end

-- }}} Cluster helpers section.

-- Tests section.

local g = t.group()

-- {{{ net.box connection tests.

local function cluster_check_net_box_conn(cluster,
                                          conn_opts, checker, store_to)
    checks('table', '?table', '?string', '?string')
    local caller_loc = utils.get_caller_loc(1)
    if store_to ~= nil then
        cluster[store_to] = {}
    end
    cluster:each(function(server)
        local uri = server_net_box_uri_with_opts(server, conn_opts)
        local creds = server_net_box_creds_with_opts(server, conn_opts)
        log.info('cluster_check_net_box_conn at %s'..
            ' for %s checker:%s uri:%s creds:%s',
            caller_loc,
            server.alias, checker,
            json.encode(uri), json.encode(creds))
        local conn = netbox.connect(uri, creds, {
            wait_connected = true,
            fetch_schema = false
        })
        if checker ~= nil then
            utils.conn_checkers[checker](conn)
        end
        if store_to == nil then
            conn:close()
        else
            cluster[store_to][server.alias] = conn
        end
    end)
end

local function cluster_drop_stale_iproto_connections(cluster)
    checks('table')
    cluster:each(function(server)
        server:exec(function()
            box.iproto.drop_connections({stale_only = true})
        end)
    end)
end

-- Checks existing stale conn to server is closed after security options
-- are changed.
g.test_net_box_conn = function()
    t.skip_if(want_to_skip.test_net_box_conn)
    local tc = test_cfg.test_net_box_conn
    local done_tm

    done_tm = start_tm('Start with plain transport.')
    -- Default cbuilder config provides client:secret user with super role.
    -- It is used by default by cluster's server net_box connection.
    -- We can eval with this user in cluster_check_net_box_conn.
    local cfg_plain = cluster_config_base({instances = {'i1'}})
    local cl = cluster_new(cfg_plain, {
        debug_log_net_box = tc.debug_log_net_box,
        debug_log_conf = tc.debug_log_conf,
    })
    cl:start({wait_until_ready = false})
    cluster_wait_until_ready(cl)
    done_tm()

    -- Test new conn.
    -- Non SSL: OK.
    cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_active', 'old_cn')
    -- SSL: error.
    cluster_check_net_box_conn(cl, {'ssl'}, 'assert_conn_error')

    done_tm = start_tm('Reload with SSL certs, no CA.')
    local cfg_ssl0 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    cluster_reload(cl, cfg_ssl0, {'ssl'})
    done_tm()

    -- Test old conn alive after reloading.
    utils.conn_checkers.assert_conn_active(cl.old_cn.i1)
    -- Test old conn became invalid after drop stale.
    cluster_drop_stale_iproto_connections(cl)
    utils.conn_checkers.assert_conn_reset(cl.old_cn.i1)

    cluster_close_net_box_conns(cl, 'old_cn')
    -- Test new conn.
    -- Non SSL: error.
    cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_error')
    -- SSL, client has no certs: OK.
    cluster_check_net_box_conn(cl, {'ssl'}, 'assert_conn_active', 'old_cn')
    -- SSL, client with CA1 certs, no client CA: OK, server don't check.
    cluster_check_net_box_conn(cl, CERTS.NC_CA1_C1, 'assert_conn_active')
    -- SSL, client with (other) CA2 certs, no client CA: OK, server don't check.
    cluster_check_net_box_conn(cl, CERTS.NC_CA2_C1, 'assert_conn_active')
    -- SSL, client with CA1 certs, CA1: OK, client trust.
    cluster_check_net_box_conn(cl, CERTS.CA1_C1, 'assert_conn_active')
    -- SSL, client with CA2 certs, CA2: error, client don't trust.
    cluster_check_net_box_conn(cl, CERTS.CA2_C1, 'assert_conn_error')

    done_tm = start_tm('Reload with SSL certs from CA1.')
    local cfg_ssl1 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.CA1_S1)
        :config()
    cluster_reload(cl, cfg_ssl1, CERTS.CA1_C1)
    done_tm()

    -- Test old conn alive after reloading.
    utils.conn_checkers.assert_conn_active(cl.old_cn.i1)
    -- Test old conn became invalid after drop stale.
    cluster_drop_stale_iproto_connections(cl)
    utils.conn_checkers.assert_conn_reset(cl.old_cn.i1)

    cluster_close_net_box_conns(cl, 'old_cn')
    -- Test new conn.
    -- Non SSL: error.
    cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_error')
    -- SSL, client has no certs: error.
    cluster_check_net_box_conn(cl, {'ssl'}, 'assert_conn_error')
    -- SSL, client with CA1 certs, no client CA: OK, server trust.
    cluster_check_net_box_conn(cl, CERTS.NC_CA1_C1, 'assert_conn_active')
    -- SSL, client with CA2 certs, no client CA: error, server don't trust.
    cluster_check_net_box_conn(cl, CERTS.NC_CA2_C1, 'assert_conn_error')
    -- SSL, client with CA1 certs, CA1: OK, client trust, server trust.
    cluster_check_net_box_conn(cl, CERTS.CA1_C1, 'assert_conn_active', 'old_cn')
    -- SSL, client with (other) CA1 certs, CA1: OK, client trust, server trust.
    cluster_check_net_box_conn(cl, CERTS.CA1_C2, 'assert_conn_active')

    done_tm = start_tm('Reload with SSL certs from CA2.')
    local cfg_ssl2 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.CA2_S1)
        :config()
    cluster_reload(cl, cfg_ssl2, CERTS.CA2_C1)
    done_tm()

    -- Test old conn alive after reloading.
    utils.conn_checkers.assert_conn_active(cl.old_cn.i1)
    -- Test old conn became invalid after drop stale.
    cluster_drop_stale_iproto_connections(cl)
    utils.conn_checkers.assert_conn_reset(cl.old_cn.i1)

    cluster_close_net_box_conns(cl, 'old_cn')
    -- Test new conn.
    -- Non SSL: error.
    cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_error')
    -- SSL, client has no certs: error.
    cluster_check_net_box_conn(cl, {'ssl'}, 'assert_conn_error')
    -- SSL, client with CA1 certs, no client CA: error, server don't trust.
    cluster_check_net_box_conn(cl, CERTS.NC_CA1_C1, 'assert_conn_error')
    -- SSL, client with CA2 certs, no client CA: OK, server trust.
    cluster_check_net_box_conn(cl, CERTS.NC_CA2_C1, 'assert_conn_active')
    -- SSL, client with CA1 certs, CA1: error, client don't trust,
    -- server don't trust.
    cluster_check_net_box_conn(cl, CERTS.CA1_C1, 'assert_conn_error')
    -- SSL, client with (other) CA1 certs, CA1: error, client don't trust,
    -- server don't trust.
    cluster_check_net_box_conn(cl, CERTS.CA1_S1, 'assert_conn_error')
    -- SSL, client with CA2 certs, CA2: OK, client trust, server trust.
    cluster_check_net_box_conn(cl, CERTS.CA2_C1, 'assert_conn_active')
    -- SSL, client with (other) CA2 certs, CA2: OK, client trust, server trust.
    cluster_check_net_box_conn(cl, CERTS.CA2_C2, 'assert_conn_active')

    cl:drop()
end

g.after_test('test_net_box_conn_inplace_cert_rotation', function(g)
    if g.inplace_tmp_dir ~= nil then
        fio.rmtree(g.inplace_tmp_dir)
        g.inplace_tmp_dir = nil
    end
end)

-- Checks that reloading the same configuration after the SSL CA,
-- certificate, and key files are replaced in place (without changing
-- their names) re-reads them from disk: the server switches to the
-- new CA, an already established client connection survives the
-- reload (the listen URIs are unchanged, so it is not dropped as
-- stale), and new clients must present a certificate signed by the
-- new CA.
g.test_net_box_conn_inplace_cert_rotation = function()
    t.skip_if(want_to_skip.test_net_box_conn_inplace_cert_rotation)
    local done_tm

    -- Temp copies of the server's CA, certificate, and key. They are
    -- rotated in place (same file names).
    g.inplace_tmp_dir = fio.tempdir()
    local tmp_ca = fio.pathjoin(g.inplace_tmp_dir, 'ca.crt')
    local tmp_server_cert = fio.pathjoin(g.inplace_tmp_dir, 'server.crt')
    local tmp_server_key = fio.pathjoin(g.inplace_tmp_dir, 'server.key')
    local function copy_server_files(ca, cert, key)
        t.assert(fio.copyfile(ca, tmp_ca))
        t.assert(fio.copyfile(cert, tmp_server_cert))
        t.assert(fio.copyfile(key, tmp_server_key))
    end

    -- The server SSL config points at the temp files. ca_file is set,
    -- so the server verifies client certificates.
    local server_ssl = {
        ca_file = tmp_ca,
        ssl_cert = tmp_server_cert,
        ssl_key = tmp_server_key,
    }

    -- Client connection options: the client verifies the server with
    -- the same temp CA file (rotated in place) and presents a client
    -- certificate from the real named files.
    local function client_opts(cert, key)
        return {ca_file = tmp_ca, ssl_cert = cert, ssl_key = key}
    end
    local client_ca1 = client_opts(CA1_CLIENT1_CERT_FILE, CA1_CLIENT1_KEY_FILE)
    local client_ca2 = client_opts(CA2_CLIENT1_CERT_FILE, CA2_CLIENT1_KEY_FILE)

    done_tm = start_tm('Start with SSL files (CA1).')
    copy_server_files(CA1_FILE, CA1_SERVER1_CERT_FILE, CA1_SERVER1_KEY_FILE)
    local cfg_plain = cluster_config_base({instances = {'i1'}})
    local cfg_ssl = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.drop_stale_connections', true)
        :set_instance_option('i1', 'iproto.ssl', server_ssl)
        :config()
    local cl = cluster_new(cfg_ssl)
    cl:start({wait_until_ready = false})
    cluster_set_net_box_opts(cl, client_ca1)
    cluster_wait_until_ready(cl)
    done_tm()

    -- Test new conn.
    -- SSL, client with CA1 certs, CA1: OK, client trust, server trust.
    -- Stored as old_cn to check it survives the in-place rotation.
    cluster_check_net_box_conn(cl, client_ca1, 'assert_conn_active', 'old_cn')
    -- SSL, client with CA2 certs, CA1: error, server don't trust.
    cluster_check_net_box_conn(cl, client_ca2, 'assert_conn_error')

    done_tm = start_tm('Rotate SSL files in place (CA1 -> CA2).')
    copy_server_files(CA2_FILE, CA2_SERVER1_CERT_FILE, CA2_SERVER1_KEY_FILE)
    -- Reload the SAME config (the listen URIs are unchanged).
    cluster_reload(cl, cfg_ssl, client_ca2)
    done_tm()

    -- Test old conn survives the reload with the stale-connections drop.
    utils.conn_checkers.assert_conn_active(cl.old_cn.i1)
    cluster_close_net_box_conns(cl, 'old_cn')

    -- Test new conn.
    -- SSL, client with CA1 certs, CA2: error, server don't trust.
    cluster_check_net_box_conn(cl, client_ca1, 'assert_conn_error')
    -- SSL, client with CA2 certs, CA2: OK, client trust, server trust.
    cluster_check_net_box_conn(cl, client_ca2, 'assert_conn_active')

    cl:drop()
end

-- }}} net.box connection tests.

-- {{{ Replication and connpool tests.

local function cluster_set_box_info_repl_write_secret(cl, val)
    checks('table', 'boolean')
    cluster_error_injection_set(cl, 'ERRINJ_BOX_INFO_REPL_WRITE_SECRET', val)
end

-- Requires: full-mesh established.
-- Collect servers repl info & repl peer config,
-- check that URIs are equal if required.
local function cluster_check_repl_status(cl, opts)
    checks('table', {
        skip = '?boolean',
        check_config = '?boolean',
        store_to = '?string',
        -- Log each server replication status in cluster_check_repl_status.
        -- values: 'peer' | 'all' | 'none'.
        debug_log_repl_info = '?string',
    })
    opts = opts or {}
    if opts.skip then
        log.info("cluster_check_repl_status: skipped")
        return
    end

    local check_config = opts.check_config or false
    local store_to = opts.store_to
    local debug_log_repl_info = opts.debug_log_repl_info or 'none'

    local old_repl_info = store_to and cl[store_to] or nil
    if store_to ~= nil then
        cl[store_to] = {}
    end

    cluster_set_box_info_repl_write_secret(cl, true)
    local master_alias = cl.test.state.leader
    log.info("cluster_check_repl_status for %s master:%s",
        cluster_collect_instances(cl), master_alias)
    cl:each(function(server)
        local repl_info
        -- Get repl_info if needed.
        if debug_log_repl_info ~= 'none' or store_to ~= nil or check_config then
            local cfg_peers
            repl_info, cfg_peers = server:exec(function()
                local config = require('config')
                local repl_info = box.info.replication
                local cfg_peers = {}
                for alias, _ in pairs(config:instances()) do
                    cfg_peers[alias] = config:instance_uri('peer',
                        {instance = alias})
                end
                return repl_info, cfg_peers
            end)
            -- Inject cfg peer info.
            for _, s in pairs(repl_info) do
                s.cfg_peer_comp = cfg_peers[s.name]
                s.cfg_peer = utils.uri_format_config_instance_uri(
                    s.cfg_peer_comp)
            end
            -- Inject old peer info.
            if old_repl_info then
                for id, s in pairs(old_repl_info[server.alias]) do
                    if repl_info[id] and repl_info[id].upstream and
                        s.upstream then
                        local peer_changed = not utils.uri_equal(
                            repl_info[id].upstream.peer, s.upstream.peer)
                        repl_info[id].upstream.old_peer = s.upstream.peer
                        repl_info[id].upstream.peer_changed = peer_changed
                    end
                end
            end
        end

        -- Save info for next conf reload.
        if store_to then
            cl[store_to][server.alias] = repl_info
        end

        -- Prepare info text.
        local repl_info_text = ''
        if debug_log_repl_info == 'peer' then
            local t = {}
            for id, s in pairs(repl_info) do
                t[id] = {
                    id = s.id,
                    name = s.name,
                    cfg_peer = s.cfg_peer,
                    cfg_peer_comp = s.cfg_peer_comp,
                    upstream = s.upstream and {
                        peer = s.upstream.peer,
                        old_peer = s.upstream.old_peer,
                        peer_changed = s.upstream.peer_changed,
                    } or nil,
                }
            end
            repl_info_text = string.format(' (filtered)'..
                'box.info.replication:\n%s', yaml.encode(t))
        elseif debug_log_repl_info == 'all' then
            utils.set_serialize_mapping(repl_info)
            repl_info_text = string.format(' box.info.replication:\n%s',
                yaml.encode(repl_info))
        end

        local is_master = server.alias == master_alias
        log.info('cluster_check_repl_status for %q is_master:%s%s',
            server.alias, is_master, repl_info_text)

        -- Check replication peer parameters equals to defined by config.
        if check_config then
            for _, repl in pairs(repl_info) do
                if repl.name ~= server.alias then
                    local peers_eq = utils.uri_equal(
                        repl.upstream.peer, repl.cfg_peer)
                    t.assert(peers_eq, string.format(
                        'server %s repl peer to %s', server.alias, repl.name))
                end
            end
        end
    end)
    cluster_set_box_info_repl_write_secret(cl, false)
end

local g2 = t.group('replication_ssl_reconfig', {
    {case = 'Ciphers changed (H1 -> H2), certs not changed, no CA'},
    {case = 'Ciphers changed (H1 -> any), certs not changed, no CA'},
    {case = 'Ciphers changed (any -> H1), certs not changed, no CA'},
    {case = 'Certs changed, no CA'},
    {case = 'Certs not changed, CA added'},
    {case = 'Certs changed, CA changed'},
})

g2.cases = {
    ['Ciphers changed (H1 -> H2), certs not changed, no CA'] = {
        set1 = {
            s1 = 'NC_CA1_S1_H1',
            c1 = 'NC_CA1_C1_H1',
            s2 = 'NC_CA2_S1_H1',
            c2 = 'NC_CA2_C1_H1',
        },
        set2 = {
            s1 = 'NC_CA1_S1_H2',
            c1 = 'NC_CA1_C1_H2',
            s2 = 'NC_CA2_S1_H2',
            c2 = 'NC_CA2_C1_H2',
        },
    },
    ['Ciphers changed (H1 -> any), certs not changed, no CA'] = {
        set1 = {
            s1 = 'NC_CA1_S1_H1',
            c1 = 'NC_CA1_C1_H1',
            s2 = 'NC_CA2_S1_H1',
            c2 = 'NC_CA2_C1_H1',
        },
        set2 = {
            s1 = 'NC_CA1_S1',
            c1 = 'NC_CA1_C1',
            s2 = 'NC_CA2_S1',
            c2 = 'NC_CA2_C1',
        },
    },
    ['Ciphers changed (any -> H1), certs not changed, no CA'] = {
        set1 = {
            s1 = 'NC_CA1_S1',
            c1 = 'NC_CA1_C1',
            s2 = 'NC_CA2_S1',
            c2 = 'NC_CA2_C1',
        },
        set2 = {
            s1 = 'NC_CA1_S1_H1',
            c1 = 'NC_CA1_C1_H1',
            s2 = 'NC_CA2_S1_H1',
            c2 = 'NC_CA2_C1_H1',
        },
    },
    ['Certs changed, no CA'] = {
        set1 = {
            s1 = 'NC_CA1_S1',
            c1 = 'NC_CA1_C1',
            s2 = 'NC_CA2_S1',
            c2 = 'NC_CA2_C1',
        },
        set2 = {
            s1 = 'NC_CA2_S1',
            c1 = 'NC_CA2_C1',
            s2 = 'NC_CA1_S1',
            c2 = 'NC_CA1_C1',
        },
    },
    ['Certs not changed, CA added'] = {
        set1 = {
            s1 = 'NC_CA1_S1',
            c1 = 'NC_CA1_C1',
            s2 = 'NC_CA1_S1',
            c2 = 'NC_CA1_C1',
        },
        set2 = {
            s1 = 'CA1_S1',
            c1 = 'CA1_C1',
            s2 = 'CA1_S1',
            c2 = 'CA1_C1',
        },
    },
    ['Certs changed, CA changed'] = {
        set1 = {
            s1 = 'CA1_S1',
            c1 = 'CA1_C1',
            s2 = 'CA1_S1',
            c2 = 'CA1_C1',
        },
        set2 = {
            s1 = 'CA2_S1',
            c1 = 'CA2_C1',
            s2 = 'CA2_S1',
            c2 = 'CA2_C1',
        },
    },
}

-- Check leader 'i1' ssl parameters of replication.peer updated
-- to given values after config reload. The gh-1672 cases.
g2.test_replication_ssl_reconfig = function(cg)
    t.skip_if(want_to_skip.test_replication_ssl_reconfig)
    t.skip_if(utils.tarantool_build_ndebug(), 'error injs are not available')
    local tc = test_cfg.test_replication_ssl_reconfig

    local p = g2.cases[cg.params.case]

    local check_repl_common_opts = {
        debug_log_repl_info = tc.debug_log_repl_info,
        store_to = 'old_repl_info',
    }

    local cfg_plain = cluster_config_base({instances = {'i1', 'i2'},
        election = false, log_level = 'info'})
    local done_tm

    done_tm = start_tm(cg.params.case..': Start with SSL certs set 1.')
    local cfg_ssl0 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS[p.set1.s1])
        :set_instance_option('i2', 'iproto.ssl', CERTS[p.set1.s2])
        :config()
    local cl = cluster_new(cfg_ssl0, {
        debug_log_net_box = tc.debug_log_net_box,
        debug_log_conf = tc.debug_log_conf,
    })
    cl:start({wait_until_ready = false})
    server_set_net_box_opts(cl['i1'], CERTS[p.set1.c1])
    server_set_net_box_opts(cl['i2'], CERTS[p.set1.c2])
    cluster_wait_until_ready(cl)
    cluster_wait_for_fullmesh(cl)
    done_tm()

    -- Collect repl_info of set1.
    cluster_check_repl_status(cl, check_repl_common_opts)

    done_tm = start_tm(cg.params.case..': Reload with SSL certs set 2.')
    local cfg_ssl1 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS[p.set2.s1])
        :set_instance_option('i2', 'iproto.ssl', CERTS[p.set2.s2])
        :config()
    cluster_reload(cl, cfg_ssl1, nil)
    cluster_zero_net_box(cl)
    server_set_net_box_opts(cl['i1'], CERTS[p.set2.c1])
    server_set_net_box_opts(cl['i2'], CERTS[p.set2.c2])
    cluster_wait_until_ready(cl)
    cluster_wait_for_fullmesh(cl)
    done_tm()

    -- Collect repl_info of set2.
    cluster_check_repl_status(cl, check_repl_common_opts)

    -- Check peer changes.
    local function check_params(actual_uri_peer, expected_params)
        local u = uri.parse(actual_uri_peer)
        t.assert(u ~= nil, 'uri.parse success expected')
        local u_p = u.params
        t.assert(u_p ~= nil)
        local actual = {
            ssl_cert = u_p.ssl_cert_file[1],
            ssl_key = u_p.ssl_key_file[1],
            ssl_ciphers = u_p.ssl_ciphers and u_p.ssl_ciphers[1] or nil,
            ca_file = u_p.ssl_ca_file and u_p.ssl_ca_file[1] or nil,
        }
        t.assert_equals(actual.ssl_cert, expected_params.ssl_cert)
        t.assert_equals(actual.ssl_key, expected_params.ssl_key)
        t.assert_equals(actual.ssl_ciphers, expected_params.ssl_ciphers)
        t.assert_equals(actual.ca_file, expected_params.ca_file)
    end

    -- Check i1 to i2 peer changes.
    local i1up2 = cl.old_repl_info.i1[2].upstream
    t.assert(i1up2.peer_changed)
    check_params(i1up2.peer, CERTS[p.set2.s1])
    -- Check i2 to i1 peer changes.
    local i2up1 = cl.old_repl_info.i2[1].upstream
    t.assert(i2up1.peer_changed)
    check_params(i2up1.peer, CERTS[p.set2.s2])

    cl:drop()
end

-- Requires: full-mesh established.
-- From each server checks connpool:
-- 1) Test call() 'box.info{}'.
-- 2) Test connect() to all other servers, cache connections
-- to check it at next step (after reloading the config).
local function cluster_check_connpool(cl, is_stale_dropped, opts)
    checks('table', '?boolean', {
        skip = '?boolean',
        store_to = 'string',
        -- Dump servers conf before test.
        debug_dump_conf = '?boolean',
        -- Log each server box.info after call().
        debug_log_call_info = '?boolean',
    })
    opts = opts or {}
    if opts.skip then
        log.info("cluster_check_connpool: skipped")
        return
    end

    if is_stale_dropped == true then
        -- Immediately after dropping stale connections on the callee instance,
        -- connpool.connect() and connpool.call() on a caller instance
        -- may fail.
        -- The connect() may return the connection that is being closed, which
        -- will error on use (1) (TOCTOU race).
        -- The call() (2) may obtain a connection that is being close or an
        -- already dead connection from a cache before renewal by the internal
        -- watchdog. See [1] for details.
        -- 1. https://github.com/tarantool/tarantool/issues/13843
        --
        -- Wait for connpool RECONNECT_AFTER to avoid both cases.
        local RECONNECT_AFTER = 3
        fiber.sleep(RECONNECT_AFTER + 0.5)
    end

    -- Arguments to pass to the server instance.
    local a = {
        is_stale_dropped = is_stale_dropped,
        store_to = opts.store_to,
        debug_log_call_info = opts.debug_log_call_info or false,
        instances = cluster_collect_instances(cl),
    }
    if opts.debug_dump_conf then cluster_servers_dump_config(cl) end

    log.info("cluster_check_connpool for %s", a.instances)
    cl:each(function(server)
        log.info("cluster_check_connpool for %q", server.alias)
        server:exec(function(args, self_alias)
            local connpool = require('experimental.connpool')
            local log = require('log')
            local yaml = require('yaml')
            local json = require('json')
            local utils = require('ssl_config_test_utils')

            -- Prepare table to cache old conns.
            if args.store_to then
                if rawget(_G, args.store_to) == nil then
                    rawset(_G, args.store_to, {})
                end
            end

            -- Check call box.info{} on remote.
            local function call(self, remote)
                log.info("cluster_check_connpool: %q calls %q", self, remote)

                local c_fn = 'box.info'
                local c_args = {}
                local c_opts = {instances = {remote}, is_async = false}
                local ok, info = pcall(connpool.call, c_fn, c_args, c_opts)
                if args.debug_log_call_info then
                    if ok then utils.replace_mt_with_serialize_mapping(info) end
                    local info_dump = yaml.encode(info)
                    log.info("cluster_check_connpool: "..
                        "%q call %q fn:%q args:%s opts:%s -> ok:%s\n%s",
                        self, remote,
                        c_fn, json.encode(c_args), json.encode(c_opts),
                        ok, info_dump)
                end
                t.assert(ok, 'success call expected')
                t.assert_equals(info.name, remote)
            end

            -- Connect remote & check conn, store it and check old conn.
            local function connect(remote)
                -- We must not close conn ourselves,
                -- because it returned from connpool cache.
                local conn = connpool.connect(remote, {fetch_schema = false})
                -- (1)
                utils.conn_checkers.assert_conn_active(conn)
                local old_conn = _G[args.store_to][remote]
                _G[args.store_to][remote] = conn
                if old_conn and args.is_stale_dropped ~= nil then
                    if args.is_stale_dropped then
                        utils.conn_checkers.assert_conn_reset(old_conn)
                    else
                        utils.conn_checkers.assert_conn_active(old_conn)
                    end
                end
            end

            for _, i in ipairs(args.instances) do
                if i ~= self_alias then
                    -- (2)
                    call(self_alias, i)
                    connect(i)
                end
            end
        end, {a, server.alias})
    end)
end

-- Check repl peer conn ssl parameters are equal to config values
-- after the config was reloaded.
-- Check that connpool old connections become invalid after dropping
-- stale connections.
g.test_replication_and_connpool_ssl_reconfig = function()
    t.skip_if(want_to_skip.test_replication_and_connpool_ssl_reconfig)
    local tc = test_cfg.test_replication_and_connpool_ssl_reconfig
    -- Error injs are not available -> skip repl test.
    if utils.tarantool_build_ndebug() then
        tc.mode = 'connpool'
    end

    local check_repl_opts = {
        skip = tc.mode == 'connpool',
        debug_log_repl_info = tc.debug_log_repl_info,
        check_config = true,
        -- Informative only, not used in this test.
        store_to = 'old_repl_info',
    }
    local check_connpool_opts = {
        skip = tc.mode == 'repl',
        debug_dump_conf = tc.debug_dump_conf,
        debug_log_call_info = tc.debug_log_call_info,
        store_to = 'old_connpool_cn',
    }

    local cfg_base = cluster_config_base({instances = {'i1', 'i2', 'i3'},
        election = false})
    local done_tm

    done_tm = start_tm('Start with plain transport.')
    local cfg_plain = cbuilder:new(cfg_base)
        -- Connpool uses replication connections, so
        -- we need to grant some privileges to replication user
        -- to allow box.info calls and evals in cluster_check_connpool.
        :set_global_option('credentials.users.replicator.privileges', {
            {
                lua_call = {'box.info'}, permissions = {'execute'},
            },
            {
                lua_eval = true, permissions = {'execute'},
            },
        })
        -- To reduce connection error rate in log, set more than 0.1.
        :set_global_option('replication.timeout', 0.1)
        :config()
    local cl = cluster_new(cfg_plain, {
        debug_log_net_box = tc.debug_log_net_box,
        debug_log_conf = tc.debug_log_conf,
    })
    cl:start({wait_until_ready = false})
    cluster_wait_until_ready(cl)
    cluster_add_package_path(cl, ('%s/?.lua'):format(test_suite_dir))
    cluster_wait_for_fullmesh(cl)
    done_tm()

    cluster_check_repl_status(cl, check_repl_opts)
    cluster_check_connpool(cl, nil, check_connpool_opts)

    done_tm = start_tm('Reload with SSL certs, no CA.')
    local cfg_ssl0 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.NC_CA1_S1)
        :set_instance_option('i2', 'iproto.ssl', CERTS.NC_CA1_S2)
        :set_instance_option('i3', 'iproto.ssl', CERTS.NC_CA1_S3)
        :config()
    cluster_reload(cl, cfg_ssl0, {'ssl'})
    cluster_wait_for_fullmesh(cl)
    done_tm()

    cluster_check_repl_status(cl, check_repl_opts)
    cluster_check_connpool(cl, false, check_connpool_opts)
    cluster_drop_stale_iproto_connections(cl)
    cluster_check_connpool(cl, true, check_connpool_opts)

    done_tm = start_tm('Reload with same SSL certs from CA1.')
    local cfg_ssl1 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.CA1_S1)
        :set_instance_option('i2', 'iproto.ssl', CERTS.CA1_S2)
        :set_instance_option('i3', 'iproto.ssl', CERTS.CA1_S3)
        :config()
    cluster_reload(cl, cfg_ssl1, CERTS.CA1_C1)
    cluster_wait_for_fullmesh(cl)
    done_tm()

    cluster_check_repl_status(cl, check_repl_opts)
    cluster_check_connpool(cl, false, check_connpool_opts)
    cluster_drop_stale_iproto_connections(cl)
    cluster_check_connpool(cl, true, check_connpool_opts)

    done_tm = start_tm('Reload with other SSL certs from CA2.')
    local cfg_ssl2 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.CA2_S1)
        :set_instance_option('i2', 'iproto.ssl', CERTS.CA2_S2)
        :set_instance_option('i3', 'iproto.ssl', CERTS.CA2_S3)
        :config()
    cluster_reload(cl, cfg_ssl2, CERTS.CA2_C1)
    cluster_wait_for_fullmesh(cl)
    done_tm()

    cluster_check_repl_status(cl, check_repl_opts)
    cluster_check_connpool(cl, false, check_connpool_opts)
    cluster_drop_stale_iproto_connections(cl)
    cluster_check_connpool(cl, true, check_connpool_opts)

    done_tm = start_tm('Reload with same SSL certs from CA2, ciphers limited.')
    local cfg_ssl3 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_instance_option('i1', 'iproto.ssl', CERTS.CA2_S1_H1)
        :set_instance_option('i2', 'iproto.ssl', CERTS.CA2_S2_H1)
        :set_instance_option('i3', 'iproto.ssl', CERTS.CA2_S3_H1)
        :config()
    cluster_reload(cl, cfg_ssl3, CERTS.CA2_C1_H1)
    cluster_wait_for_fullmesh(cl)
    done_tm()

    cluster_check_repl_status(cl, check_repl_opts)
    cluster_check_connpool(cl, false, check_connpool_opts)
    cluster_drop_stale_iproto_connections(cl)
    cluster_check_connpool(cl, true, check_connpool_opts)

    cl:drop()
end

-- }}} Replication and connpool tests.

-- {{{ Deferred replication reconnect tests.

local function cluster_replication_has_ssl(cl)
    local res = true
    cl:each(function(server)
        local replication = server:exec(function()
            return box.cfg.replication
        end)
        for _, u in ipairs(uri.parse_many(replication)) do
            local transport = u.params and u.params.transport
            res = res and transport ~= nil and transport[1] == 'ssl'
        end
    end)
    return res
end

local function cluster_replication_has_cert(cl, cert)
    local res = true
    cl:each(function(server)
        local replication = server:exec(function()
            return box.cfg.replication
        end)
        for _, u in ipairs(uri.parse_many(replication)) do
            local cert_file = u.params and u.params.ssl_cert_file
            res = res and cert_file ~= nil and cert_file[1] == cert
        end
    end)
    return res
end

local function cluster_grep_log(cl, pattern)
    local res = false
    cl:each(function(server)
        res = res or server:grep_log(pattern) ~= nil
    end)
    return res
end

-- gh-13172: a reload that changes URIs of the replicaset
-- instances applies iproto.listen at once and reconnects the
-- replication with the new URIs after the reload jitter.
local function check_replication_reconnect_delay(jitter)
    t.tarantool.skip_if_not_enterprise()
    local message = 'URIs of the replicaset instances are changed'

    local cfg_plain = cbuilder:new(
            cluster_config_base({instances = {'i1', 'i2'}}))
        :set_global_option('config.reload_jitter', jitter)
        :config()
    local cl = cluster_new(cfg_plain)
    cl:start()
    cluster_wait_for_fullmesh(cl)

    local cfg_ssl = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    local start = clock.monotonic()
    cluster_reload(cl, cfg_ssl, {'ssl'})

    if jitter > 0 then
        t.assert_not(cluster_replication_has_ssl(cl))
        t.assert(cluster_grep_log(cl, message))
        cl:each(function(server)
            t.assert(server:exec(function()
                local name = 'config.box_cfg.replication_reconnect'
                for _, f in pairs(require('fiber').info()) do
                    if f.name == name then
                        return true
                    end
                end
                return false
            end))
        end)
        helpers.retrying({timeout = jitter + 5}, function()
            t.assert(cluster_replication_has_ssl(cl))
        end)
        t.assert_ge(clock.monotonic() - start, jitter)
    else
        t.assert(cluster_replication_has_ssl(cl))
        t.assert_not(cluster_grep_log(cl, message))
    end
    cluster_wait_for_fullmesh(cl)
end

g.test_replication_reconnect_delay = function()
    check_replication_reconnect_delay(2)
end

g.test_replication_reconnect_no_delay = function()
    check_replication_reconnect_delay(0)
end

-- gh-13172: a reload that changes only the SSL certificates of the
-- instances reconnects the replication after the reload jitter too.
g.test_replication_reconnect_ssl_only_change = function()
    t.tarantool.skip_if_not_enterprise()
    local jitter = 2

    local cfg_plain = cbuilder:new(
            cluster_config_base({instances = {'i1', 'i2'}}))
        :set_global_option('config.reload_jitter', jitter)
        :config()
    local cl = cluster_new(cfg_plain)
    cl:start()
    cluster_wait_for_fullmesh(cl)

    local cfg_ca1 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    cluster_reload(cl, cfg_ca1, {'ssl'})
    helpers.retrying({timeout = jitter + 5}, function()
        t.assert(cluster_replication_has_cert(cl, CERTS.NC_CA1_S1.ssl_cert))
    end)
    cluster_wait_for_fullmesh(cl)

    local cfg_ca2 = cbuilder:new(cfg_ca1)
        :set_global_option('iproto.ssl', CERTS.NC_CA2_S1)
        :config()
    local start = clock.monotonic()
    cluster_reload(cl, cfg_ca2, {'ssl'})
    t.assert(cluster_replication_has_cert(cl, CERTS.NC_CA1_S1.ssl_cert))
    helpers.retrying({timeout = jitter + 5}, function()
        t.assert(cluster_replication_has_cert(cl, CERTS.NC_CA2_S1.ssl_cert))
    end)
    t.assert_ge(clock.monotonic() - start, jitter)
    cluster_wait_for_fullmesh(cl)
end

-- gh-13172: a reload during the reconnect delay doesn't lose the
-- pending reconnect: the latest configuration is applied at the
-- original deadline, also if the reload fails. A reload changing
-- the URIs again starts a new delay.
local function check_replication_reconnect_second_reload(cfg_func, cert,
                                                         new_delay)
    t.tarantool.skip_if_not_enterprise()
    local jitter = 4

    local cfg_plain = cbuilder:new(
            cluster_config_base({instances = {'i1', 'i2'}}))
        :set_global_option('config.reload_jitter', jitter)
        :config()
    local cl = cluster_new(cfg_plain)
    cl:start()
    cluster_wait_for_fullmesh(cl)

    local cfg_ssl1 = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    local start = clock.monotonic()
    cluster_reload(cl, cfg_ssl1, {'ssl'})
    require('fiber').sleep(jitter / 2)

    local start2 = clock.monotonic()
    pcall(cluster_reload, cl, cfg_func(cfg_ssl1), {'ssl'})
    t.assert_not(cluster_replication_has_ssl(cl))
    helpers.retrying({timeout = jitter + 5}, function()
        t.assert(cluster_replication_has_ssl(cl))
    end)
    if new_delay then
        t.assert_ge(clock.monotonic() - start2, jitter)
    else
        local elapsed = clock.monotonic() - start
        t.assert_ge(elapsed, jitter)
        t.assert_lt(elapsed, jitter * 1.5)
    end
    t.assert(cluster_replication_has_cert(cl, cert))
    cluster_wait_for_fullmesh(cl)
end

g.test_replication_reconnect_unrelated_second_reload = function()
    check_replication_reconnect_second_reload(function(cfg)
        return cbuilder:new(cfg):set_global_option('log.level', 'verbose')
            :config()
    end, CERTS.NC_CA1_S1.ssl_cert)
end

g.test_replication_reconnect_ssl_second_reload = function()
    check_replication_reconnect_second_reload(function(cfg)
        return cbuilder:new(cfg):set_global_option('iproto.ssl',
            CERTS.NC_CA2_S1):config()
    end, CERTS.NC_CA2_S1.ssl_cert, true)
end

g.test_replication_reconnect_failed_second_reload = function()
    check_replication_reconnect_second_reload(function(cfg)
        local res = table.deepcopy(cfg)
        res.unknown_option = true
        return res
    end, CERTS.NC_CA1_S1.ssl_cert)
end

-- gh-13172: iproto.drop_stale_connections drops connections
-- accepted on the old URIs once the reload interval is over.
local function check_drop_stale_connections(drop_stale)
    t.tarantool.skip_if_not_enterprise()
    local jitter = 2

    local cfg_plain = cbuilder:new(cluster_config_base())
        :set_global_option('config.reload_jitter', jitter)
        :set_global_option('iproto.drop_stale_connections', drop_stale)
        :config()
    local cl = cluster_new(cfg_plain)
    cl:start()
    cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_active', 'old_cn')

    local cfg_ssl = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    local start = clock.monotonic()
    cluster_reload(cl, cfg_ssl, {'ssl'})
    t.assert(cl.old_cn.i1:is_connected())

    if drop_stale then
        helpers.retrying({timeout = jitter + 5}, function()
            t.assert_not(cl.old_cn.i1:is_connected())
        end)
        t.assert_ge(clock.monotonic() - start, jitter)
    else
        require('fiber').sleep(jitter + 1)
        t.assert(cl.old_cn.i1:is_connected())
    end
    cluster_close_net_box_conns(cl, 'old_cn')
end

g.test_drop_stale_connections = function()
    check_drop_stale_connections(true)
end

g.test_keep_stale_connections = function()
    check_drop_stale_connections(false)
end

-- gh-13172, gh-13287: the replication reconnect with the new URIs
-- doesn't start a new election term. It requires the instances to
-- disable election fencing before any of them reconnects, so a
-- reload interval is needed.
local function check_replication_reconnect_keeps_term(opts)
    t.tarantool.skip_if_not_enterprise()
    local jitter = 2
    local cfg_plain = cbuilder:new(cluster_config_base({
            instances = {'i1', 'i2', 'i3'},
            election = true,
        }))
        :set_global_option('config.reload_jitter', jitter)
        :set_global_option('iproto.drop_stale_connections',
            opts.drop_stale or false)
        :config()
    local cl = cluster_new(cfg_plain)
    cl:start()
    cluster_wait_for_fullmesh(cl)
    if opts.drop_stale then
        cluster_check_net_box_conn(cl, {'plain'}, 'assert_conn_active',
            'old_cn')
    end

    local function terms()
        local res = {}
        cl:each(function(server)
            res[server.alias] = server:exec(function()
                return box.info.election.term
            end)
        end)
        return res
    end
    local old_terms = terms()

    local cfg_ssl = cbuilder:new(cfg_plain)
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', CERTS.NC_CA1_S1)
        :config()
    cluster_reload(cl, cfg_ssl, {'ssl'})
    if opts.second_reload then
        require('fiber').sleep(jitter / 4)
        local cfg_ssl2 = cbuilder:new(cfg_ssl)
            :set_global_option('log.level', 'verbose')
            :config()
        cluster_reload(cl, cfg_ssl2, {'ssl'})
    end

    helpers.retrying({timeout = jitter + 10}, function()
        t.assert(cluster_replication_has_ssl(cl))
        cl:each(function(server)
            t.assert_equals(server:exec(function()
                return box.cfg.election_fencing_mode
            end), 'soft')
        end)
        if opts.drop_stale then
            for _, conn in pairs(cl.old_cn) do
                t.assert_not(conn:is_connected())
            end
        end
    end)
    if opts.drop_stale then
        cluster_close_net_box_conns(cl, 'old_cn')
    end
    cluster_wait_for_fullmesh(cl)
    t.assert_equals(terms(), old_terms)
end

g.test_replication_reconnect_keeps_term = function()
    check_replication_reconnect_keeps_term({})
end

g.test_drop_stale_connections_keeps_term = function()
    check_replication_reconnect_keeps_term({drop_stale = true})
end

g.test_second_reload_keeps_term = function()
    check_replication_reconnect_keeps_term({second_reload = true})
end

-- }}} Deferred replication reconnect tests.

-- {{{ Rollback tests.

-- Verify that a failed iproto.listen reload caused by an invalid SSL
-- certificate is rolled back to the previously working value if the old
-- and new certificate paths (the old and new URI) differ.
g.test_rollback_ok_iproto_listen_failed_cert_new = function()
    local instances = {'i1', 'i2'}
    local old_ok_param = CERTS.CA1_S1
    local cfg = cbuilder:new(cluster_config_base({instances = instances}))
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', old_ok_param)
        :config()
    local cl = cluster_new(cfg)
    cl:start({wait_until_ready = false})
    cluster_set_net_box_opts(cl, CERTS.CA1_C1)
    cluster_wait_until_ready(cl)
    cluster_wait_for_fullmesh(cl)
    -- Collect old URIs.
    local old_uri = {}
    cl:each(function(srv)
        old_uri[srv.alias] = {
            uri = server_net_box_uri_with_opts(srv, CERTS.CA1_C1),
            creds = srv.net_box_credentials,
        }
    end)

    local bad_new_param = table.deepcopy(old_ok_param)
    bad_new_param.ssl_cert = bad_new_param.ssl_key
    local cfg_bad = cbuilder:new(cfg)
        :set_global_option('iproto.ssl', bad_new_param)
        :config()
    local errors = cluster_reload(cl, cfg_bad, nil, true)
    local error_instances = {}
    for alias, err in pairs(errors) do
        table.insert(error_instances, alias)
        t.assert_equals('SSLError', err.type)
        t.assert_str_contains(err.message, 'Error loading SSL certificate')
    end
    t.assert_items_equals(error_instances, instances,
        'expect an error on all instances')
    -- Check the cluster is ready after the erroneous reconfig.
    cluster_wait_for_fullmesh(cl)

    -- Check connect via old URIs.
    cl:each(function(srv)
        local u = old_uri[srv.alias]
        local conn = netbox.connect(u.uri, u.creds)
        utils.conn_checkers.assert_conn_active(conn)
    end)

    cl:drop()
end

g.after_test('test_rollback_fail_iproto_listen_failed_cert_inplace',
function(g)
    if g.inplace_tmp_dir ~= nil then
        fio.rmtree(g.inplace_tmp_dir)
        g.inplace_tmp_dir = nil
    end
end)

-- Verify that a failed iproto.listen reload caused by an invalid SSL
-- certificate fails to roll back if the old and new certificate paths
-- (the old and new URI) are the same.
-- The cluster instances stop serving.
g.test_rollback_fail_iproto_listen_failed_cert_inplace = function()
    -- A temp copy of the server certificate, corrupted in place (the
    -- same file name). The key file is used as-is and stays valid.
    g.inplace_tmp_dir = fio.tempdir()
    local tmp_server_cert = fio.pathjoin(g.inplace_tmp_dir, 'server.crt')
    t.assert(fio.copyfile(CA1_SERVER1_CERT_FILE, tmp_server_cert))

    local server_ssl = {
        ca_file = CA1_FILE,
        ssl_cert = tmp_server_cert,
        ssl_key = CA1_SERVER1_KEY_FILE,
    }

    local instances = {'i1', 'i2'}
    local cfg = cbuilder:new(cluster_config_base({instances = instances}))
        :set_global_option('iproto.listen', {SSL_SOCK})
        :set_global_option('iproto.ssl', server_ssl)
        :config()
    local cl = cluster_new(cfg, {debug_log_conf = true})
    cl:start({wait_until_ready = false})
    cluster_set_net_box_opts(cl, CERTS.CA1_C1)
    cluster_wait_until_ready(cl)
    cluster_wait_for_fullmesh(cl)
    -- Collect old URIs.
    local old_uri = {}
    cl:each(function(srv)
        old_uri[srv.alias] = {
            uri = server_net_box_uri_with_opts(srv, CERTS.CA1_C1),
            creds = srv.net_box_credentials,
        }
    end)

    t.assert(fio.copyfile(CA1_SERVER1_KEY_FILE, tmp_server_cert))
    local errors = cluster_reload(cl, cfg, nil, false)
    local error_instances = {}
    for alias, err in pairs(errors) do
        table.insert(error_instances, alias)
        t.assert_equals('SSLError', err.type)
        t.assert_str_contains(err.message, 'Error loading SSL certificate')
    end
    t.assert_items_equals(error_instances, instances,
        'expect an error on all instances')

    -- Check connect via old URIs.
    cl:each(function(srv)
        local u = old_uri[srv.alias]
        local conn = netbox.connect(u.uri, u.creds)
        utils.conn_checkers.assert_conn_error(conn)
    end)

    cl:drop()
end

-- }}} Rollback tests.
