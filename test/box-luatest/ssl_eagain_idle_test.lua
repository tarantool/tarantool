-- tags: parallel
--
-- Probabilistic repro of the SSL iostream EAGAIN bug (src/lib/core/ssl.c).
-- Requires parallel run with 16/32/... repeats at n_workers = n_CPUs.
--
-- ssl_iostream_read() treats SSL_ERROR_SYSCALL as fatal and returns
-- IOSTREAM_ERROR. This is documented behavior:
-- "SSL_ERROR_SYSCALL: Some non-recoverable, fatal I/O error occurred" [1].
-- 
-- 1. https://docs.openssl.org/master/man3/SSL_get_error/#return-values
-- 
-- But under some cluster configuration and load, ssl_iostream_read()
-- may receive SSL_ERROR_SYSCALL + EAGAIN (instead of the expected
-- SSL_ERROR_WANT_READ). EAGAIN is not fatal, and handling it as fatal
-- leads to cluster malfunction: full-mesh replication can't be
-- re-established after reconfiguration within a reasonable time.
-- 
-- Scenario:
--   * 3-instance fullmesh bootstrapped with SSL key/cert and NO ca,
--   * then ALL instances switch listen + replication to SSL WITH ca
--     (mutual verification) via a config reload,
--   * cluster_wait_for_fullmesh() then catches the disconnect loop.
--   * replication_timeout = 0.1 (instead of the default 1s) is used;
--     this is a common value for Tarantool tests.
--
-- The helpers below are extracted (and trimmed of debug logging) from
-- test/config-luatest/ssl_config_test.lua.

local checks = require('checks')
local fio = require('fio')
local t = require('luatest')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')
local log = require('log')
local json = require('json')
local helpers = require('luatest.helpers')

-- {{{ Certs.

local CERT_DIR = fio.pathjoin(fio.abspath(os.getenv('SOURCEDIR') or '.'),
                              'test/ssl_cert')
local CA1_FILE = fio.pathjoin(CERT_DIR, 'ca.crt')
-- Only 3 server certs exist; all are signed by ca.crt and Tarantool doesn't
-- do hostname verification, so they are reused cyclically across instances.
local CA1_SERVER_CERTS = {
    {cert = fio.pathjoin(CERT_DIR, 'server.crt'),
     key  = fio.pathjoin(CERT_DIR, 'server.key')},
    {cert = fio.pathjoin(CERT_DIR, 'server_2.crt'),
     key  = fio.pathjoin(CERT_DIR, 'server_2.key')},
    {cert = fio.pathjoin(CERT_DIR, 'server_3.crt'),
     key  = fio.pathjoin(CERT_DIR, 'server_3.key')},
}
local CA1_CLIENT1_CERT_FILE = fio.pathjoin(CERT_DIR, 'client.crt')
local CA1_CLIENT1_KEY_FILE = fio.pathjoin(CERT_DIR, 'client.key')
local CERTS_CA1_C1 = {
    ca_file = CA1_FILE,
    ssl_key = CA1_CLIENT1_KEY_FILE,
    ssl_cert = CA1_CLIENT1_CERT_FILE,
}

local COMMON_URI = 'unix/:./{{ instance_name }}.iproto'
local PLAIN_SOCK = {uri = COMMON_URI}
local SSL_SOCK = {uri = COMMON_URI, params = {transport = 'ssl'}}

-- }}} Certs.

-- {{{ Cluster helpers (trimmed from ssl_config_test).

local function cluster_config_base(opts)
    checks('?table')
    opts = opts or {}
    local instances = opts.instances or {'i1'}
    local main_i = instances[1]
    local c = cbuilder:new(nil) -- start from cbuilder base_config
        :set_global_option('iproto.listen', {PLAIN_SOCK})
    for _, i in ipairs(instances) do
        c:add_instance(i, {})
    end
    c:set_replicaset_option('replication.bootstrap_strategy', 'config')
    c:set_replicaset_option('bootstrap_leader', main_i)
    c:set_replicaset_option('replication.failover', 'manual')
    c:set_replicaset_option('leader', main_i)
    c:set_replicaset_option('replication.connect_timeout', 10)
    return c:config()
end

local function server_net_box_uri_with_opts(server, opts)
    checks('table', {
        [1] = '?string',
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

local function server_set_net_box_opts(server, opts)
    checks('table', '?table')
    server.net_box_uri = server_net_box_uri_with_opts(server, opts)
end

local function cluster_zero_net_box(cl)
    checks('table')
    cl:each(function(server) server.net_box = nil end)
end

local function cluster_set_net_box_opts(cl, opts)
    checks('table', '?table')
    cl:each(function(server) server_set_net_box_opts(server, opts) end)
end

local function cluster_wait_until_ready(cl)
    checks('table')
    cl:each(function(server) server:wait_until_ready() end)
end

local function cluster_reload(cl, new_config, net_box_conn_opts)
    checks('table', '?table', '?table')
    cl:reload(new_config)
    if net_box_conn_opts ~= nil then
        cluster_zero_net_box(cl)
        cluster_set_net_box_opts(cl, net_box_conn_opts)
        cluster_wait_until_ready(cl)
    end
end

local function cluster_new(cfg)
    local cl = cluster:new(cfg)
    cl.test = {state = {}}
    return cl
end

local function cluster_collect_instances(cl)
    checks('table')
    local instances = {}
    cl:each(function(server) table.insert(instances, server.alias) end)
    return instances
end

local function cluster_test_state_update_leader(cl)
    checks('table')
    local cc = cl:config()
    local rs1 = cc.groups['group-001'].replicasets['replicaset-001']
    local failover = rs1.replication.failover
    if failover == 'manual' then
        cl.test.state.leader = rs1.leader or '???'
    else
        cl.test.state.leader = '???'
    end
end

local function cluster_wait_for_fullmesh(cl, opts)
    checks('table', {timeout = '?number', delay = '?number'})
    if not opts then opts = {} end
    local config = {timeout = opts.timeout or 60, delay = opts.delay or 0.1}
    local instances = cluster_collect_instances(cl)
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

-- }}} Cluster helpers.

local g = t.group()

local INSTANCES = {}
for n = 1, 3 do
    table.insert(INSTANCES, ('i%d'):format(n))
end

-- Build an SSL config from the plain base: SSL listen + per-instance
-- iproto.ssl (server cert/key, reused cyclically); with_ca adds ca_file
-- (mutual verification).
local function build_ssl_cfg(cfg_base, with_ca)
    local b = cbuilder:new(cfg_base)
        :set_global_option('iproto.listen', {SSL_SOCK})
    for n, name in ipairs(INSTANCES) do
        local c = CA1_SERVER_CERTS[((n - 1) % #CA1_SERVER_CERTS) + 1]
        local ssl = {ssl_key = c.key, ssl_cert = c.cert}
        if with_ca then
            ssl.ca_file = CA1_FILE
        end
        b:set_instance_option(name, 'iproto.ssl', ssl)
    end
    return b:config()
end

g.test_ssl_applier_eagain_on_ca_reconfig = function()
    local cfg_base = cluster_config_base({instances = INSTANCES})

    -- 1. Bootstrap a 3-instance fullmesh with SSL key/cert and NO ca.
    local cfg_ssl0 = build_ssl_cfg(cfg_base, false)
    local cl = cluster_new(cfg_ssl0)
    cl:start({wait_until_ready = false})
    cluster_set_net_box_opts(cl, {'ssl'})
    cluster_wait_until_ready(cl)
    cluster_wait_for_fullmesh(cl)

    -- 2. Switch listen + replication to SSL WITH ca (mutual verification)
    --    on all instances. The URI changes (ssl_ca_file added) -> a
    --    deferred reconnect is triggered on each instance.
    local cfg_ssl1 = build_ssl_cfg(cfg_base, true)
    cluster_reload(cl, cfg_ssl1, CERTS_CA1_C1)

    -- 3. With the EAGAIN bug, a caught-up applier's idle SSL_read returns
    --    EAGAIN -> treated as a fatal error -> disconnect/subscribe loop,
    --    so fullmesh never stabilizes within the timeout.
    cluster_wait_for_fullmesh(cl, {timeout = 75})

    cl:drop()
end
