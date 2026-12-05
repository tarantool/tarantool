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
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN_DELAY', false)
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', false)
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN', false)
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
--   * during the initial join the relay is reported as 'joining' with a live
--     idle (RELAY_JOIN);
--   * once the initial join is over the relay goes back to RELAY_OFF, so no
--     downstream is reported while the replica is being registered;
--   * after the replica subscribes the relay is reported as (RELAY_FOLLOW).
--
g.test_downstream_status_joining_during_fetch_snapshot = function(cg)
    t.tarantool.skip_if_not_debug()
    local replica_uuid = uuid.str()

    -- 2.1 - before the initial join there is no relay to this replica at all.
    cg.master:exec(function(replica_uuid)
        t.assert_equals(_G.find_replica_info(replica_uuid), nil)
        -- Stop the relay inside relay_send() during the initial join.
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', true)
        -- Stop the join right after the initial join, before the final one.
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', true)
    end, {replica_uuid})
    cg.replica = new_replica(cg, replica_uuid)
    cg.replica:start({wait_until_ready = false})

    -- 2.2 - the initial join is held in relay_send(): the relay is 'joining'
    -- with a live idle.
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert(info)
            t.assert(info.downstream)
            t.assert_equals(info.downstream.status, 'joining')
            t.assert_type(info.downstream.idle, 'number')
        end, {replica_uuid})
    end)
    -- Release the relay; the initial join finishes and the join is held again
    -- by ERRINJ_REPLICA_JOIN_DELAY, but now the relay is already RELAY_OFF.
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', false)
    end)

    -- 2.4 - a successful initial join leaves the relay in RELAY_OFF, so no
    -- downstream is reported. In particular it must not be 'stopped'.
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert_not_equals(info, nil, 'the replica is not registered ' ..
                                'after the initial join')
            t.assert_equals(info.downstream, nil, 'a successful initial ' ..
                            'join must not leave a downstream status')
        end, {replica_uuid})
    end)
    -- Let the join continue and the replica subscribe.
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_REPLICA_JOIN_DELAY', false)
    end)

    -- 2.5 - the replica has subscribed, the relay is following it.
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
-- RELAY_STOPPED and propagate the error object, so that box.info shows the
-- 'stopped' downstream together with the error message.
--
g.test_downstream_status_stopped_on_error = function(cg)
    t.tarantool.skip_if_not_debug()
    local replica_uuid = uuid.str()
    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN', true)
    end)
    cg.replica = new_replica(cg, replica_uuid)
    cg.replica:start({wait_until_ready = false})

    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid)
            local info = _G.find_replica_info(replica_uuid)
            t.assert(info)
            t.assert(info.downstream)
            t.assert_equals(info.downstream.status, 'stopped')
            t.assert_equals(info.downstream.message,
                            "Error injection 'relay initial join'")
        end, {replica_uuid})
    end)
end

--
-- The scenario from the ticket: a replica fetching a snapshot disconnects and
-- must not be removed by the anonymous replica GC with the WAL GC consumer it
-- still needs. The replica's own relay sends the read view and must keep its
-- last_row_time up to date during the transfer.
--
g.test_anon_replica_not_expired_after_long_transfer = function(cg)
    t.tarantool.skip_if_not_debug()
    local ttl = 1
    local replica_uuid = uuid.str()

    cg.master:exec(function(ttl)
        box.cfg{replication_anon_ttl = ttl}
        -- Stop the relay inside relay_send() during the fetch_snapshot.
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', true)
        -- Keep the request alive after the last row, before flushing it.
        t.assert_equals(box.error.injection.set(
            'ERRINJ_RELAY_INITIAL_JOIN_DELAY', true), 'ok')
    end, {ttl})
    cg.replica = new_replica(cg, replica_uuid, true)
    cg.replica:start({wait_until_ready = false})

    -- A timestamp left at relay creation must already be expired by the time
    -- we allow the snapshot rows through.
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid, ttl)
            local anon = box.info.replication_anon()[replica_uuid]
            t.assert(anon)
            t.assert(anon.downstream)
            t.assert_equals(anon.downstream.status, 'joining')
            t.assert_gt(anon.downstream.idle, 2 * ttl)
        end, {replica_uuid, ttl})
    end)

    cg.master:exec(function()
        box.error.injection.set('ERRINJ_RELAY_SEND_DELAY', false)
    end)
    t.helpers.retrying({timeout = wait_timeout}, function()
        cg.master:exec(function(replica_uuid, ttl)
            local anon = box.info.replication_anon()[replica_uuid]
            t.assert(anon)
            t.assert(anon.downstream)
            t.assert_equals(anon.downstream.status, 'joining')
            t.assert_lt(anon.downstream.idle, ttl / 2,
                        'snapshot rows must refresh the relay timestamp')
        end, {replica_uuid, ttl})
    end)

    cg.replica:stop()
    cg.master:exec(function(replica_uuid, timeout)
        box.error.injection.set('ERRINJ_RELAY_INITIAL_JOIN_DELAY', false)
        -- RELAY_STOPPED alone does not mean that the connection guard has
        -- been released. Only this exec request may remain in progress.
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_equals(box.stat.net.REQUESTS.current, 1)
        end)
        t.assert(box.info.replication_anon()[replica_uuid])
        local consumer_name = 'replica ' .. replica_uuid
        local found = false
        for _, consumer in pairs(box.info.gc().consumers) do
            if consumer.name == consumer_name then
                found = true
            end
        end
        t.assert(found, 'the disconnected replica must retain its GC consumer')
    end, {replica_uuid, wait_timeout})

    -- After the replica has been idle for the TTL it is eventually removed -
    -- the fix only postpones the removal, it does not prevent it.
    cg.master:exec(function(replica_uuid, timeout)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_not(box.info.replication_anon()[replica_uuid])
        end)
    end, {replica_uuid, wait_timeout})
end
