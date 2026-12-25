local t = require('luatest')
local replica_set = require('luatest.replica_set')
local server = require('luatest.server')
local net_box = require('net.box')
local fiber = require('fiber')
local fio = require('fio')
local luuid = require('uuid')

local g = t.group()

g.before_each(function(cg)
    cg.replica_set = replica_set:new{}
    cg.master = cg.replica_set:build_and_add_server{
        alias = 'master',
        box_cfg = {checkpoint_count = 1, wal_cleanup_delay = 0},
    }
    cg.replica = cg.replica_set:build_and_add_server{
        alias = 'replica',
        box_cfg = {replication = cg.master.net_box_uri, read_only = true},
    }
    cg.replica_set:start()
    cg.master:exec(function()
        box.schema.space.create('test'):create_index('pk')
        box.schema.space.create('local_test', {is_local = true})
            :create_index('pk')
    end)
    cg.replica:wait_for_vclock_of(cg.master)
end)

g.after_each(function(cg)
    cg.replica_set:drop()
end)

g.test_gc_after_xlog_gap = function(cg)
    local master_id = cg.master:get_instance_id()
    local replica_uuid = cg.replica:get_instance_uuid()
    cg.replica:exec(function() box.snapshot() end)
    local old_vclock = cg.replica:get_vclock()
    local old_xlogs = fio.glob(fio.pathjoin(cg.master.workdir, '*.xlog'))
    t.assert_gt(#old_xlogs, 0)
    cg.master:exec(function()
        box.space.test:replace{1}
        box.snapshot()
        -- Opening another WAL lets the relay advance the consumer.
        box.space.test:replace{2}
    end)
    cg.replica:wait_for_vclock_of(cg.master)
    t.helpers.retrying({}, function()
        for _, path in ipairs(old_xlogs) do
            t.assert_not(fio.path.exists(path))
        end
    end)
    local gc_before = cg.master:exec(function() return box.info.gc().vclock end)
    t.assert_gt(gc_before[master_id], old_vclock[master_id])

    -- Lose the replica's updates since its snapshot. Recover without an
    -- upstream to prevent automatic rebootstrap from hiding the WAL gap.
    cg.replica:stop()
    for _, path in ipairs(fio.glob(cg.replica.workdir .. '/*.xlog')) do
        t.assert(fio.unlink(path))
    end
    cg.replica.box_cfg.replication = {}
    cg.replica:start()
    t.assert_equals(cg.replica:get_vclock()[master_id], old_vclock[master_id])

    for _ = 1, 2 do
        cg.replica:update_box_cfg{
            replication = cg.master.net_box_uri,
            replication_connect_quorum = 0,
        }
        cg.replica:exec(function(id)
            t.helpers.retrying({}, function()
                local message = box.info.replication[id].upstream.message or ''
                t.assert_str_contains(message, 'Missing .xlog')
            end)
            box.cfg{replication = {}}
        end, {master_id})
        cg.master:exec(function(uuid)
            t.helpers.retrying({}, function()
                t.assert_equals(box.info.gc().consumers, {})
            end)
            t.assert_not_equals(box.space._gc_consumers:get{uuid}, nil)
        end, {replica_uuid})
    end

    local xlogs = fio.glob(fio.pathjoin(cg.master.workdir, '*.xlog'))
    t.assert_gt(#xlogs, 0)
    cg.master:exec(function(gc_before)
        -- A large local component used to mask the replicated component
        -- going backwards when GC compared vclock sums.
        local count = box.info.gc().signature + 1
        for i = 1, count do box.space.local_test:replace{i} end
        box.snapshot()
        local gc_vclock = box.info.gc().vclock
        t.assert_ge(gc_vclock[box.info.id], gc_before[box.info.id])
        t.assert_equals(gc_vclock[box.info.id], box.info.lsn)
    end, {gc_before})
    t.helpers.retrying({}, function()
        for _, path in ipairs(xlogs) do
            t.assert_not(fio.path.exists(path))
        end
    end)

    -- After rebootstrap the same consumer must protect WALs again.
    cg.replica.box_cfg.replication = cg.master.net_box_uri
    cg.replica:restart()
    cg.replica:wait_for_vclock_of(cg.master)
    cg.master:wait_for_downstream_to(cg.replica)
    cg.master:exec(function(uuid)
        local consumers = box.info.gc().consumers
        t.assert_equals(#consumers, 1)
        t.assert_equals(consumers[1].name, 'replica ' .. uuid)
        t.assert_equals(consumers[1].vclock[box.info.id], box.info.lsn)
    end, {replica_uuid})
end

--
-- The consumer must be deactivated when the relay fails to feed a replica that
-- registers with a stale vclock, and a repeated deactivation must be a no-op.
--

local g_register = t.group('gc consumer deactivated on register')

local function setmap(map)
    return setmetatable(map, {__serialize = 'map'})
end

-- Fills the master with a few checkpoints and returns the vclock of its first
-- row, which falls behind the retained WALs once the garbage is collected.
local function prepare_stale_wal(cg)
    cg.master:exec(function()
        box.schema.space.create('test'):create_index('pk')
        box.space.test:replace{1}
    end)
    local vclock = cg.master:exec(function() return box.info.vclock end)
    cg.master:exec(function()
        for i = 2, 4 do
            box.space.test:replace{i}
            box.snapshot()
        end
        box.space.test:replace{5}
    end)
    return vclock
end

-- Emulates the ENOSPC emergency of the WAL thread to collect the WAL
-- files that are not needed for recovery from the last checkpoint.
local function collect_wal_garbage(cg, count)
    cg.master:exec(function(count)
        for _ = 1, count do
            box.error.injection.set('ERRINJ_WAL_FALLOCATE', 1)
            pcall(box.space.test.replace, box.space.test, {100})
        end
    end, {count})
end

local function encode_register(cg, uuid, vclock)
    return box.iproto.encode_packet(
        {[box.iproto.key.SYNC] = cg.conn:_next_sync(),
         [box.iproto.key.REQUEST_TYPE] = box.iproto.type.REGISTER},
        {[box.iproto.key.INSTANCE_UUID] = uuid,
         [box.iproto.key.INSTANCE_NAME] = 'stale-replica',
         [box.iproto.key.VCLOCK] = setmap(vclock)})
end

local function assert_consumer_inactive(cg, uuid)
    cg.master:exec(function(uuid)
        t.assert_equals(box.info.gc().consumers, {})
        t.helpers.retrying({}, function()
            local consumer = box.space._gc_consumers:get{uuid}
            t.assert_not_equals(consumer, nil)
            t.assert_equals(consumer.opts, {type = 'replica'})
        end)
    end, {uuid})
end

g_register.before_each(function(cg)
    cg.master = server:new{box_cfg = {checkpoint_count = 2,
                                      wal_cleanup_delay = 0}}
    cg.master:start()
    cg.conn = net_box.connect(cg.master.net_box_uri)
    cg.conn:wait_connected()
end)

g_register.after_each(function(cg)
    cg.conn:close()
    if cg.replica ~= nil then
        cg.replica:drop()
    end
    cg.master:drop()
end)

g_register.test_register_gap_deactivates_consumer = function(cg)
    t.tarantool.skip_if_not_debug()
    local uuid = luuid.str()
    local vclock = prepare_stale_wal(cg)
    collect_wal_garbage(cg, 3)
    local ok, err = pcall(cg.conn._inject, cg.conn,
                          encode_register(cg, uuid, vclock))
    t.assert(not ok)
    t.assert_equals(err.code, box.error.XLOG_GAP)
    assert_consumer_inactive(cg, uuid)
end

g_register.test_deactivate_inactive_consumer = function(cg)
    t.tarantool.skip_if_not_debug()
    local uuid = luuid.str()
    local vclock = prepare_stale_wal(cg)

    cg.master:exec(function()
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', true)
    end)
    local result
    fiber.create(function()
        local ok, err = pcall(cg.conn._inject, cg.conn,
                              encode_register(cg, uuid, vclock))
        result = {ok = ok, err = err}
    end)
    -- Wait until the consumer is positioned at the stale vclock. The REGISTER
    -- request is then held between the positioning and the final join.
    cg.master:exec(function()
        t.helpers.retrying({}, function()
            t.assert_equals(#box.info.gc().consumers, 1)
        end)
    end)
    -- Deactivate the consumer before the relay notices the gap.
    cg.master:exec(function()
        t.helpers.retrying({}, function()
            box.error.injection.set('ERRINJ_WAL_FALLOCATE', 1)
            pcall(box.space.test.replace, box.space.test, {100})
            t.assert_equals(box.info.gc().consumers, {})
        end)
    end)
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', false)
    end)
    t.helpers.retrying({}, function()
        t.assert_not_equals(result, nil)
    end)
    t.assert(not result.ok)
    t.assert_equals(result.err.code, box.error.XLOG_GAP)
    assert_consumer_inactive(cg, uuid)
    -- The relay's deactivation of the inactive consumer is a no-op, so the
    -- consumer was deactivated exactly once.
    cg.master:exec(function()
        require('log').info('gh_13209_log_flush')
    end)
    t.helpers.retrying({}, function()
        local file = fio.open(cg.master.log_file, {'O_RDONLY'})
        t.assert_not_equals(file, nil)
        local log = file:read()
        file:close()
        t.assert_str_contains(log, 'gh_13209_log_flush')
        t.assert_equals(select(2, log:gsub('deactivated WAL consumer', '')),
                        1)
    end)
end
