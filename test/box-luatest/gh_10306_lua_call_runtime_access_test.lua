local t = require('luatest')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local g = t.group()

local config = cbuilder:new()
    :add_instance('i-001', {})
    :set_global_option('credentials.users.alice')
    :set_global_option('credentials.users.alice.password', 'ALICE')
    :config()

local function access_error_msg(user, func)
    local templ = 'Execute access to function \'%s\' is denied for user \'%s\''
    return string.format(templ, func, user)
end

local function define_access_error_msg_function(server)
    server:exec(function(access_error_msg)
        rawset(_G, 'access_error_msg', loadstring(access_error_msg))
    end, {string.dump(access_error_msg)})
end

g.test_lua_call_runtime_priv_grant = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local netbox = require('net.box')
        local config = require('config')
        local uri = config:instance_uri().uri
        local con = netbox.connect(uri, {user='alice', password='ALICE'})

        rawset(_G, 'foo', function() return true end)
        rawset(_G, 'bar', function() return true end)

        -- Try to call 'foo' for user `alice`. Check that user `alice` does not
        -- have privileges to call `foo`.
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'foo'),
                                  function() con:call('foo') end)

        -- Grant access to call function `foo` for user `alice`.
        box.internal.lua_call_runtime_priv_grant('alice', 'foo')
        t.assert(con:call('foo'))

        -- Check that user `alice` does not have permission to call functions
        -- other than `foo`.
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'bar'),
                                  function() con:call('bar') end)
    end)
end

g.test_lua_call_runtime_priv_reset = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local netbox = require('net.box')
        local config = require('config')
        local uri = config:instance_uri().uri
        local con = netbox.connect(uri, {user='alice', password='ALICE'})

        rawset(_G, 'foo', function() return true end)
        rawset(_G, 'bar', function() return true end)

        -- Grant access to call functions `foo` and `bar` for user `alice`.
        box.internal.lua_call_runtime_priv_grant('alice', 'foo')
        box.internal.lua_call_runtime_priv_grant('alice', 'bar')

        t.assert(con:call('foo'))
        t.assert(con:call('bar'))

        -- Reset access to call lua functions. Verify that user `alice` does not
        -- have privileges to call any functions.
        box.internal.lua_call_runtime_priv_reset()
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'foo'),
                                  function() con:call('foo') end)
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'bar'),
                                  function() con:call('bar') end)
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'baz'),
                                  function() con:call('baz') end)
    end)
end

g.test_grant_universe_lua_call = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local netbox = require('net.box')
        local config = require('config')
        local uri = config:instance_uri().uri
        local con = netbox.connect(uri, {user='alice', password='ALICE'})

        rawset(_G, 'foo', function() return true end)
        rawset(_G, 'bar', function() return true end)

        -- Grant universe access to user `alice`.
        box.internal.lua_call_runtime_priv_grant('alice', '')

        -- Universe access gives privileges to call any non-builtins functions.
        t.assert(con:call('foo'))
        t.assert(con:call('bar'))

        -- Universe access does not allow calling built-in functions.
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'box.info'),
                                  function() con:call('box.info') end)
    end)
end

g.test_grant_builtins_lua_call = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local netbox = require('net.box')
        local config = require('config')
        local uri = config:instance_uri().uri
        local con = netbox.connect(uri, {user='alice', password='ALICE'})

        t.assert_error_msg_equals(_G.access_error_msg('alice', 'box.info'),
                                  function() con:call('box.info') end)

        -- Grant access to call builtins for user `alice`.
        box.internal.lua_call_runtime_priv_grant('alice', 'box.info')

        -- Check that user `alice` can call built-in functions.
        local info1 = con:call('box.info')
        info1.uptime = nil
        info1.election.leader_idle = nil
        local info2 = box.info()
        info2.uptime = nil
        info2.election.leader_idle = nil
        t.assert_equals(info1, info2)
    end)
end

g.test_lua_call_runtime_priv_source = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local netbox = require('net.box')
        local config = require('config')
        local uri = config:instance_uri().uri
        local con = netbox.connect(uri, {user='alice', password='ALICE'})

        rawset(_G, 'foo', function() return true end)
        rawset(_G, 'bar', function() return true end)
        rawset(_G, 'baz', function() return true end)

        -- `foo` is granted by config (default), `bar` by database, `baz` by
        -- both.
        box.internal.lua_call_runtime_priv_grant('alice', 'foo')
        box.internal.lua_call_runtime_priv_grant('alice', 'bar', 'database')
        box.internal.lua_call_runtime_priv_grant('alice', 'baz', 'config')
        box.internal.lua_call_runtime_priv_grant('alice', 'baz', 'database')
        t.assert(con:call('foo'))
        t.assert(con:call('bar'))
        t.assert(con:call('baz'))

        -- Reset of one source keeps privileges granted by the other one.
        box.internal.lua_call_runtime_priv_reset('database')
        t.assert(con:call('foo'))
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'bar'),
                                  function() con:call('bar') end)
        t.assert(con:call('baz'))

        box.internal.lua_call_runtime_priv_grant('alice', 'bar', 'database')
        box.internal.lua_call_runtime_priv_reset()
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'foo'),
                                  function() con:call('foo') end)
        t.assert(con:call('bar'))
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'baz'),
                                  function() con:call('baz') end)

        box.internal.lua_call_runtime_priv_reset('database')
        t.assert_error_msg_equals(_G.access_error_msg('alice', 'bar'),
                                  function() con:call('bar') end)
    end)
end

g.test_lua_call_runtime_priv_invalid_usage = function()
    local cluster = cluster:new(config)
    cluster:start()
    define_access_error_msg_function(cluster['i-001'])
    cluster['i-001']:exec(function()
        local grant = box.internal.lua_call_runtime_priv_grant
        local reset = box.internal.lua_call_runtime_priv_reset
        local msg
        msg = 'Usage: box.internal.lua_call_runtime_priv_grant(' ..
              'user, func[, source])'
        t.assert_error_msg_equals(msg, grant)
        t.assert_error_msg_equals(msg, grant, 'alice')
        t.assert_error_msg_equals(msg, grant, 5, 'foo')
        t.assert_error_msg_equals(msg, grant, 'alice', 'foo', 'config', 1)
        msg = 'Usage: box.internal.lua_call_runtime_priv_reset([source])'
        t.assert_error_msg_equals(msg, reset, 'config', 'database')
        msg = 'Invalid runtime privilege source'
        t.assert_error_msg_equals(msg, grant, 'alice', 'foo', 'bad')
        t.assert_error_msg_equals(msg, grant, 'alice', 'foo', 5)
        t.assert_error_msg_equals(msg, reset, 'bad')
        t.assert_error_msg_equals(msg, reset, 5)
    end)
end
