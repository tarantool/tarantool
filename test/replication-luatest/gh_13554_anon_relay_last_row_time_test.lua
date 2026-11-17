local server = require('luatest.server')
local t = require('luatest')
local uuid = require('uuid')

local g = t.group('anon-relay-last-row-time')

local wait_timeout = 120

--
-- Number of rows in the space which is sent to a joining replica.
--
local row_count = 10

g.before_each(function(cg)
    cg.master = server:new({
        alias = 'master',
        box_cfg = { replication_timeout = 0.1 },
    })
    cg.master:start()
    cg.master:exec(function(count)
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, count do
            s:replace({i, i})
        end
        --
        -- Find the replica entry in box.info by its UUID. It may be reported
        -- either in box.info.replication (once it has an id) or in
        -- box.info.replication_anon() (before registration), depending on the
        -- bootstrap stage. Defined here so that exec closures can call it
        -- without carrying upvalues.
        --
        rawset(_G, 'find_replica_info', function(replica_uuid)
            local info = box.info.replication_anon()[replica_uuid]
            if info ~= nil then
                return info
            end
            for _, replica in pairs(box.info.replication) do
                if replica.uuid == replica_uuid then
                    return replica
                end
            end
            return nil
        end)
    end, {row_count})
end)

g.after_each(function(cg)
    if cg.replica ~= nil then
        cg.replica:drop()
        cg.replica = nil
    end
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', false)
        box.error.injection.set('ERRINJ_ENGINE_JOIN_DELAY', false)
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', false)
        box.error.injection.set('ERRINJ_WAL_SYNC', false)
    end)
    cg.master:drop()
end)

--
-- Create a regular or anonymous replica which bootstraps from the master.
--
local function new_replica(cg, replica_uuid, is_anon)
    return server:new({
        alias = 'replica',
        box_cfg = {
            instance_uuid = replica_uuid,
            replication_anon = is_anon,
            read_only = is_anon,
            replication = {cg.master.net_box_uri},
            replication_timeout = 0.1,
        },
    })
end

--
-- Walk a joining replica through all the relay states reported by box.info:
--   * before the initial join the replica has no downstream (RELAY_OFF);
--   * during the initial join the relay is reported as 'send_snapshot' with a
--     live idle (RELAY_SEND_SNAPSHOT);
--   * once the initial join is over the relay is reported as 'stopped'
--     (RELAY_STOPPED) while the replica is being registered;
--   * after the replica subscribes the relay is reported as (RELAY_FOLLOW).
--
g.test_downstream_status_during_fetch_snapshot = function(cg)
    t.tarantool.skip_if_not_debug()
    local replica_uuid = uuid.str()

    -- Before the initial join there is no relay to this replica.
    cg.master:exec(function(replica_uuid)
        t.assert_equals(_G.find_replica_info(replica_uuid), nil)
        -- Stop the relay inside relay_send() during the initial join.
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', true)
        -- Stop the join right after the initial join, before the final one.
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', true)
    end, {replica_uuid})
    cg.replica = new_replica(cg, replica_uuid)
    cg.replica:start({wait_until_ready = false})

    -- The initial join is paused in relay_send().
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert(info)
            t.assert(info.downstream)
            t.assert_equals(info.downstream.status, 'send_snapshot')
            t.assert_type(info.downstream.idle, 'number')
        end, {replica_uuid})
    end)
    -- Release the relay; the initial join finishes and the join is held again
    -- by ERRINJ_REPLICA_JOIN_DELAY, but now the relay is already RELAY_STOPPED.
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', false)
    end)

    -- A successful initial join leaves the relay in RELAY_STOPPED,
    -- just like a successful final join.
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert_not_equals(info, nil, 'the replica is not registered ' ..
                                'after the initial join')
            t.assert_equals(info.downstream, {status = 'stopped'})
        end, {replica_uuid})
    end)
    -- Let the join continue and the replica subscribe.
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', false)
    end)

    -- The relay follows the replica once it subscribes.
    cg.replica:wait_until_ready()
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert(info)
            t.assert(info.downstream)
            t.assert_equals(info.downstream.status, 'follow')
        end, {replica_uuid})
    end)
end

--
-- A failed initial join or fetch_snapshot must leave the relay in
-- RELAY_STOPPED, just like a successful transfer.
--
g.test_downstream_status_stopped_on_error = function(cg)
    t.tarantool.skip_if_not_debug()
    local replica_uuid = uuid.str()
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_WAL_SYNC', true)
    end)
    cg.replica = new_replica(cg, replica_uuid)
    cg.replica:start({wait_until_ready = false})

    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert(info)
            t.assert(info.downstream)
            t.assert_equals(info.downstream.status, 'stopped')
        end, {replica_uuid})
    end)
end

-- The anonymous replica GC uses the last row time to decide whether to
-- retain the replica's WAL consumer after a disconnect during a snapshot.
g.test_anon_relay_updates_last_row_time_during_fetch_snapshot = function(cg)
    t.tarantool.skip_if_not_debug()
    local replica_uuid = uuid.str()
    cg.master:exec(function()
        -- Pause before and after sending the snapshot metadata.
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', true)
        t.assert_equals(box.error.injection.set(
            'ERRINJ_ENGINE_JOIN_DELAY', true), 'ok')
    end)
    cg.replica = new_replica(cg, replica_uuid, true)
    cg.replica:start({wait_until_ready = false})

    cg.master:exec(function(replica_uuid, timeout)
        local fiber = require('fiber')
        local function last_row_time()
            local anon = box.info.replication_anon()[replica_uuid]
            t.assert(anon)
            t.assert(anon.downstream)
            t.assert_equals(anon.downstream.status, 'send_snapshot')
            -- Both values use the same event loop clock, so a delay
            -- between observations does not affect the comparison.
            return fiber.clock() - anon.downstream.idle
        end
        local before
        t.helpers.retrying({timeout = timeout}, function()
            before = last_row_time()
            t.assert_lt(before, fiber.clock())
        end)
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', false)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_gt(last_row_time(), before)
        end)
        box.error.injection.set('ERRINJ_ENGINE_JOIN_DELAY', false)
    end, {replica_uuid, wait_timeout})
    cg.replica:wait_until_ready()
end
