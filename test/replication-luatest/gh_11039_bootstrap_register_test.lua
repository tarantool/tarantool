local t = require('luatest')
local replica_set = require('luatest.replica_set')
local fio = require('fio')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local g = t.group()
local wait_timeout = 120

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.replica_set = replica_set:new{}
    cg.master = cg.replica_set:build_and_add_server({
        alias = 'master',
        box_cfg = {
            election_mode = 'manual',
            replication_synchro_quorum = 'N',
            replication_synchro_timeout = wait_timeout,
        },
    })
    cg.master:start()
    cg.master:exec(function()
        box.ctl.promote()
        local s = box.schema.space.create('test', {is_sync = true})
        s:create_index('pk')
        s:insert{1}
    end)
    cg.replica = cg.replica_set:build_and_add_server({
        alias = 'replica',
        box_cfg = {
            replication = {cg.master.net_box_uri},
            instance_name = 'replica',
            read_only = true,
        },
    })
end)

g.after_each(function(cg)
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN_DELAY', false)
        box.error.injection.set('ERRINJ_WAL_SYNC_DELAY', false)
        box.cfg{replication_synchro_quorum = 1}
    end)
    cg.replica_set:drop()
end)

local function assert_registered(cg)
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.replica:assert_follows_upstream(cg.master:get_instance_id())
    end)
    cg.replica:exec(function()
        t.assert_gt(box.info.id, 0)
        t.assert_equals(box.info.name, 'replica')
        t.assert_equals(box.space.test:select(), {{1}})
    end)
    cg.master:exec(function()
        t.assert_equals(box.space._cluster:count(), 2)
    end)
end

g.test_bootstrap = function(cg)
    cg.replica:start()
    assert_registered(cg)
    cg.replica:restart()
    assert_registered(cg)
end

g.test_bootstrap_with_unnamed_cluster_row = function(cg)
    local uuid = require('uuid').str()
    cg.master:exec(function(uuid)
        box.space._cluster:insert{7, uuid}
    end, {uuid})
    cg.replica.box_cfg.instance_uuid = uuid
    cg.replica.box_cfg.replication = {cg.master.net_box_uri,
                                      cg.replica.net_box_uri}
    cg.replica:start()
    assert_registered(cg)
    cg.master:exec(function(uuid)
        local row = box.space._cluster:get{7}
        t.assert_equals(row:totable(), {7, uuid, 'replica'})
    end, {uuid})
end

g.test_anonymous_bootstrap = function(cg)
    cg.replica.box_cfg.instance_name = nil
    cg.replica.box_cfg.replication_anon = true
    cg.replica:start()
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.replica:assert_follows_upstream(cg.master:get_instance_id())
    end)
    cg.replica:exec(function()
        t.assert_equals(box.info.id, 0)
        t.assert_equals(box.space.test:select(), {{1}})
    end)
    cg.master:exec(function()
        t.assert_equals(box.space._cluster:count(), 1)
    end)
end

-- Model a retry of REGISTER: the master already has the replica's row,
-- but the replica's initial snapshot is missing it. REGISTER waits for
-- a WAL sync before returning the existing registration.
local function pause_registration(cg)
    local uuid = require('uuid').str()
    cg.replica.box_cfg.instance_uuid = uuid
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN_DELAY', true)
    end)
    cg.replica:start({wait_until_ready = false})
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert(cg.replica:grep_log('assigned id 1 to replica'))
    end)
    cg.master:exec(function(uuid)
        box.space._cluster:insert{2, uuid, 'replica'}
        box.error.injection.set('ERRINJ_WAL_SYNC_DELAY', true)
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN_DELAY', false)
    end, {uuid})
    local msg = ('registering replica ' .. uuid):gsub('%-', '%%-')
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert(cg.master:grep_log(msg))
    end)
end

g.test_sync_transaction_during_register = function(cg)
    pause_registration(cg)
    cg.master:exec(function(timeout)
        t.assert_equals(box.info.synchro.quorum, 2)
        local lsn = box.info.lsn
        local fiber = require('fiber')
        local f = fiber.new(function() box.space.test:insert{2} end)
        f:set_joinable(true)
        rawset(_G, 'insert_f', f)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_equals(box.info.synchro.queue.len, 1)
            t.assert_gt(box.info.lsn, lsn)
        end)
        -- Include the unconfirmed transaction in the registration stream.
        box.error.injection.set('ERRINJ_WAL_SYNC_DELAY', false)
    end, {wait_timeout})
    cg.replica:wait_until_ready()
    cg.master:exec(function(timeout)
        t.assert((_G.insert_f:join(timeout)))
        _G.insert_f = nil
        t.assert_equals(box.info.synchro.queue.len, 0)
    end, {wait_timeout})
    cg.replica:wait_for_vclock_of(cg.master)
    cg.replica:exec(function()
        t.assert_equals(box.space.test:select(), {{1}, {2}})
        t.assert_equals(box.info.synchro.queue.len, 0)
    end)
end

g.test_restart_during_registration = function(cg)
    pause_registration(cg)
    -- The first checkpoint has no own ID or name yet.
    local snapshots = fio.glob(fio.pathjoin(cg.replica.workdir, '*.snap'))
    t.assert_not_equals(snapshots, {})
    cg.replica.process:kill(9)
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert_not(cg.replica.process:is_alive())
    end)
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_WAL_SYNC_DELAY', false)
    end)
    cg.replica:restart()
    assert_registered(cg)
end

local g_config = t.group('config')

g_config.test_restart_named_replica_from_initial_snapshot = function()
    local config = cbuilder:new()
        :set_replicaset_option('replication.failover', 'manual')
        :set_replicaset_option('leader', 'i-001')
        :add_instance('i-001', {})
        :add_instance('i-002', {})
        :config()
    local cluster = cluster:new(config)
    cluster:start()
    cluster:each(function(server)
        server:exec(function(name)
            t.assert_equals(box.info.status, 'running')
            t.assert_equals(box.info.name, name)
        end, {server.alias})
    end)
    -- Leave the first initial checkpoint in place: no box.snapshot().
    cluster['i-002']:stop()
    cluster['i-002']:start()
    t.assert_not(cluster['i-002']:grep_log(
        'Instance name for i%-002 is not set in snapshot and ' ..
        'UUID is missing in the config'))
    -- The name is taken from the registration in WAL and validated
    -- right after WAL recovery, not only after box.cfg{} returns.
    t.assert_not(cluster['i-002']:grep_log('Instance name mismatch'))
    cluster['i-002']:exec(function()
        t.assert_equals(box.info.id, 2)
        t.assert_equals(box.info.name, 'i-002')
        t.assert_equals(box.space._cluster:get{2}[3], 'i-002')
    end)
end

g_config.test_reject_another_instances_initial_snapshot = function()
    local config = cbuilder:new()
        :set_replicaset_option('replication.failover', 'manual')
        :set_replicaset_option('leader', 'i-001')
        :add_instance('i-001', {})
        :add_instance('i-002', {})
        :config()
    local cluster = cluster:new(config)
    cluster:start()
    local replica = cluster['i-002']
    local dirs = replica:exec(function()
        local fio = require('fio')
        local snapshot = require('internal.config.utils.snapshot')
        local paths = fio.glob(fio.pathjoin(box.cfg.memtx_dir, '*.snap'))
        t.assert_equals(#paths, 1)
        t.assert_equals(snapshot.get_names(paths[1]).has_own_row, false)
        return {
            snapshot = fio.abspath(box.cfg.memtx_dir),
            wal = fio.abspath(box.cfg.wal_dir),
        }
    end)
    local id = replica:get_instance_id()
    local master = cluster['i-001']
    local registration = master:exec(function(id)
        return box.space._cluster:get{id}:totable()
    end, {id})
    replica:stop()

    local instances = config.groups['group-001']
        .replicasets['replicaset-001'].instances
    instances['i-002'] = nil
    instances['i-003'] = {
        snapshot = {dir = dirs.snapshot},
        wal = {dir = dirs.wal},
    }
    cluster:sync(config)
    local other = cluster['i-003']
    other:start({wait_until_ready = false})
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert_not(other.process:is_alive())
    end)
    t.assert(other:grep_log('Instance name mismatch'))
    t.assert_not(other:grep_log('ready to accept requests'))
    master:exec(function(registration)
        t.assert_equals(box.space._cluster:get{registration[1]}:totable(),
                        registration)
    end, {registration})
end
