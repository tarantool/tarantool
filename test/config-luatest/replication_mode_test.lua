local t = require('luatest')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')
local treegen = require('luatest.treegen')
local instance_config = require('internal.config.instance_config')
local cluster_config = require('internal.config.cluster_config')
local configdata = require('internal.config.configdata')
local helpers = require('test.config-luatest.helpers')
local g = t.group()

local function make_config(mode, compat_value, failover)
    return cbuilder:new()
        :set_global_option('compat.box_cfg_replication_mode', compat_value)
        :set_global_option('replication.mode', mode)
        :set_global_option('replication.failover', failover or 'off')
        :add_instance('i-001', {})
        :config()
end

local function validate(config)
    cluster_config:validate(config)
    local iconfig = cluster_config:instantiate(config, 'i-001')
    return configdata.new(iconfig, config, 'i-001')
end

g.test_scopes = function()
    for _, option in ipairs({'replication.mode',
                              'compat.box_cfg_replication_mode'}) do
        local value = option == 'replication.mode' and 'sync' or 'new'
        for _, scope in ipairs({'global', 'group', 'replicaset', 'instance'}) do
            local config = cbuilder:new():add_instance('i-001', {}):config()
            local group = config.groups['group-001']
            local rs = group.replicasets['replicaset-001']
            local scopes = {global = config, group = group, replicaset = rs,
                instance = rs.instances['i-001']}
            instance_config:set(scopes[scope], option, value)
            if scope == 'group' or scope == 'instance' then
                t.assert_error_msg_contains('must not be present in the ' ..
                    scope .. ' scope', cluster_config.validate,
                    cluster_config, config)
            else
                cluster_config:validate(config)
            end
        end
    end
end

g.test_desired_validation = function()
    for _, value in ipairs({false, true}) do
        local config = cbuilder:new(make_config('sync', 'new', 'supervised'))
            :set_global_option(
                'failover.replicasets.replicaset-001.synchro_mode', value)
            :config()
        t.assert_error_msg_contains('synchro_mode is forbidden',
                                    validate, config)
    end
    for _, failover in ipairs({'off', 'manual'}) do
        t.assert_error_msg_contains('requires replication.failover', validate,
            make_config('sync', 'new', failover))
    end
    t.assert_error_msg_contains('cannot be used with replication.failover',
        validate, make_config('async', 'new', 'election'))

    local config = cbuilder:new(make_config('sync', 'new', 'supervised'))
        :set_global_option('replication.election_mode', 'candidate'):config()
    t.assert_error_msg_contains('to be deduced from replication.mode and ' ..
        'replication.anon when replication.failover = "supervised"',
        validate, config)
end

g.test_async_election_off = function()
    local config = cbuilder:new(make_config('async', 'new', 'election'))
        :set_instance_option('i-001', 'replication.election_mode', 'off')
        :add_instance('i-002', {replication = {election_mode = 'off'}})
        :config()
    t.assert_error_msg_equals('replication.mode = "async" cannot be used ' ..
        'with replication.failover = "election" in replicaset "replicaset-001"',
        validate, config)
end

--
-- New compat is deferred until after box.cfg() on reload, but must already
-- be active before the first box.cfg().
--
local function before_box_cfg()
    local t = require('luatest')
    local compat = require('compat')
    if rawget(_G, 'compat_checked_before_cfg') then
        return
    end
    t.assert_type(box.cfg, 'function')
    t.assert(compat.box_cfg_replication_mode:is_new())
    rawset(_G, 'compat_checked_before_cfg', true)
end

g.test_startup_sync_new_supervised = function()
    local config = cbuilder:new(make_config('sync', 'new', 'supervised'))
        :set_global_option('app.file', 'before_cfg.lua'):config()
    local c = cluster:new(config, {setsearchroot = false})
    treegen.write_file(c._dir, 'before_cfg.lua', ([[
        -- --- #tarantool.metadata.v1
        -- early_load: true
        -- ...
        loadstring(%q)()
    ]]):format(string.dump(before_box_cfg)))
    c:start()
end

--
-- Old compat ignores the dedicated replication mode, so sync/off is valid.
--
g.test_startup_sync_old_off = function()
    local c = cluster:new(make_config('sync', 'old', 'off'))
    c:start()
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_old())
        t.assert_equals(box.cfg.replication_mode, 'sync')
        t.assert_equals(box.cfg.election_mode, 'off')
    end)
end

g.test_peer_mismatch = function()
    helpers.failure_case({
        options = {
            ['replication.mode'] = 'async',
            ['compat.box_cfg_replication_mode'] = 'old',
        },
        env = {TT_REPLICATION_MODE = 'sync'},
        exp_err = 'must agree across replicaset',
    })
end

g.test_anonymous_election = function()
    local config = cbuilder:new(make_config('sync', 'new', 'election'))
        :add_instance('i-002', {replication = {election_mode = 'voter'}})
        :add_instance('i-003', {replication = {
            anon = true, election_mode = 'off',
        }})
        :config()
    local c = cluster:new(config)
    c:start()
    c['i-001']:wait_for_election_leader()
    c['i-001']:exec(function()
        box.schema.space.create('s'):create_index('pk')
        box.space.s:insert{1}
        box.ctl.replication_sync{include_anon = true, timeout = 60}
    end)
    c['i-003']:exec(function() t.assert_equals(box.space.s:select(), {{1}}) end)
end

local reload = t.group('replication_mode_reload')

reload.before_all(function(cg)
    cg.cluster = cluster:new(make_config('async', 'old'), nil,
                             {auto_cleanup = false})
    cg.cluster:start()
end)

reload.after_all(function(cg)
    cg.cluster:drop()
end)

reload.test_reload = function(cg)
    local c = cg.cluster
    local sync = make_config('sync', 'new', 'supervised')
    c:reload(sync)
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_new())
        t.assert_equals(box.cfg.replication_mode, 'sync')
        t.assert_equals(box.cfg.election_mode, 'manual')
        box.ctl.promote()
        box.schema.space.create('s'):create_index('pk')
        box.space.s:insert{1}
        box.ctl.txn_sync()
    end)
    local async = make_config('async', 'new', 'supervised')
    c:reload(async)
    c['i-001']:exec(function()
        t.assert_equals(box.cfg.election_mode, 'off')
        t.assert(box.info.ro)
        box.ctl.demote()
    end)
    -- Reverse compat while changing to an election mode invalid for new async.
    local legacy = make_config('async', 'old', 'supervised')
    legacy = cbuilder:new(legacy):set_global_option(
        'failover.replicasets.replicaset-001.synchro_mode', true):config()
    c:reload(legacy)
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_old())
        t.assert_equals(box.cfg.election_mode, 'manual')
        t.assert_equals(box.space.s.is_sync, false)
    end)
    c:reload(sync)
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_new())
        t.assert_equals(box.cfg.replication_mode, 'sync')
        t.assert_equals(box.cfg.election_mode, 'manual')
    end)
    c:reload(make_config('async', 'old'))
    c['i-001']:exec(function() box.space.s:drop() end)
end

--
-- Enabling new compat happens after box.cfg(). A pending synchronous
-- transaction prevents entering async, but the mode and election settings
-- already applied under old compat remain in effect.
--
reload.test_failed_reload_keeps_applied_settings = function(cg)
    local c = cg.cluster
    local config = make_config('sync', 'old', 'supervised')
    config = cbuilder:new(config):set_global_option(
        'failover.replicasets.replicaset-001.synchro_mode', true):config()
    c:reload(config)
    c['i-001']:exec(function()
        box.ctl.promote()
        box.schema.space.create('s', {is_sync = true}):create_index('pk')
        box.cfg{replication_synchro_quorum = 2}
        box.begin()
        box.space.s:insert{1}
        box.commit{wait = 'submit'}
        box.ctl.wal_sync()
    end)
    local async = make_config('async', 'new', 'supervised')
    async = cbuilder:new(async):set_global_option(
        'replication.synchro_quorum', 2):config()
    t.assert_error_msg_contains('empty synchronous queue', c.reload, c, async)
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_old())
        t.assert_equals(box.cfg.replication_mode, 'async')
        t.assert_equals(box.cfg.election_mode, 'off')
        t.assert_equals(box.space.s.is_sync, true)
        -- Turning elections off froze the owned queue. Reclaim it under old
        -- compat to finish the transaction before retrying the reload.
        box.cfg{
            election_mode = 'manual',
            replication_synchro_quorum = 1
        }
        box.ctl.promote()
        box.ctl.txn_sync()
    end)
    c:reload(make_config('async', 'new', 'supervised'))
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_new())
        t.assert_equals(box.space.s.is_sync, nil)
        box.ctl.demote()
    end)
    c:reload(make_config('async', 'old'))
    c['i-001']:exec(function() box.space.s:drop() end)
end

--
-- The current sync/off combination cannot enable new compat. Apply the
-- desired election mode first so that one reload can enable the new behavior.
--
reload.test_reload_compat_validation = function(cg)
    local c = cg.cluster
    c:reload(make_config('sync', 'old'))
    local config = make_config('sync', 'new', 'supervised')
    c:reload(config)
    c['i-001']:exec(function()
        t.assert(require('compat').box_cfg_replication_mode:is_new())
        t.assert_equals(box.cfg.replication_mode, 'sync')
        t.assert_equals(box.cfg.election_mode, 'manual')
    end)
    c:reload(make_config('async', 'old'))
end

--
-- A schema annotation can defer both directions of a compat change. Other
-- options still take effect in the first stage. Reapplying a value must not
-- run its action again.
--
reload.test_compat_applier_stages = function(cg)
    local c = cg.cluster
    c['i-001']:exec(function()
        local compat = require('compat')
        local config = require('config')
        local applier = require('internal.config.applier.compat')
        local instance_config = require('internal.config.instance_config')
        local schema = instance_config.schema.fields.compat.fields
            .json_escape_forward_slash
        local values = config._configdata._iconfig_def.compat
        local option = compat._options().json_escape_forward_slash
        local action = option.action
        local calls = 0
        option.action = function(is_new)
            calls = calls + 1
            action(is_new)
        end
        schema.apply_stage = function(value)
            t.assert_equals(value, values.json_escape_forward_slash)
            return 'stage_2'
        end
        for i, value in ipairs({'old', 'new'}) do
            local was_new = compat.json_escape_forward_slash:is_new()
            values.json_escape_forward_slash = value
            values.yaml_pretty_multiline = value
            applier.stage_1.apply(config)
            t.assert_equals(compat.json_escape_forward_slash:is_new(), was_new)
            t.assert_equals(compat.yaml_pretty_multiline:is_new(),
                            value == 'new')
            t.assert_equals(calls, i - 1)
            applier.stage_2.apply(config)
            t.assert_equals(compat.json_escape_forward_slash:is_new(),
                            value == 'new')
            t.assert_equals(calls, i)
            applier.stage_1.apply(config)
            applier.stage_2.apply(config)
            t.assert_equals(calls, i)
        end

        schema.apply_stage = true
        t.assert_error_msg_contains('assertion failed',
                                   applier.stage_1.apply, config)
        schema.apply_stage = function() return 'stage_3' end
        t.assert_error_msg_contains('assertion failed',
                                   applier.stage_1.apply, config)
        schema.apply_stage = nil
        option.action = action
        compat.json_escape_forward_slash = 'default'
        compat.yaml_pretty_multiline = 'default'
    end)
    c:reload(make_config('async', 'old'))
end
