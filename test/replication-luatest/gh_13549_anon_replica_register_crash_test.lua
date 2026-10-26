local t = require('luatest')
local replica_set = require('luatest.replica_set')
local server = require('luatest.server')

local g = t.group()

local wait_timeout = 120

local function wait_for_registration(master, timeout)
    master:exec(function(timeout)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_equals(box.space._cluster:count(), 2)
        end)
    end, {timeout})
end

local function assert_replica_follows_the_master(replica, master_id)
    replica:exec(function(id, timeout)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert_equals(box.info.replication[id].upstream.status, 'follow')
        end)
    end, {master_id, wait_timeout})
end

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.replica_set = replica_set:new{}
    cg.master = cg.replica_set:build_and_add_server({alias = 'master'})
    cg.master_uri = server.build_listen_uri('master', cg.replica_set.id)
    cg.replica = cg.replica_set:build_and_add_server({
        alias = 'replica',
        box_cfg = {
            replication = {cg.master_uri},
            replication_anon = true,
            read_only = true,
        },
    })
    cg.replica_set:start()
end)

g.after_each(function(cg)
    cg.replica_set:drop()
end)

local function crash_during_registration(cg)
    local master_id = cg.master:get_instance_id()
    assert_replica_follows_the_master(cg.replica, master_id)
    cg.replica:exec(function()
        -- Arm the WAL delay when the replica applies its own _cluster row.
        box.space._cluster:on_replace(function(_, new)
            if new ~= nil and new.uuid == box.info.uuid then
                box.error.injection.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
            end
        end)
        require('fiber').new(function()
            box.cfg{replication_anon = false}
        end)
    end)
    -- The master has already committed the registration
    wait_for_registration(cg.master, wait_timeout)
    cg.replica:exec(function(timeout)
        t.helpers.retrying({timeout = timeout}, function()
            t.assert(box.error.injection.get('ERRINJ_WAL_DELAY'))
        end)
    end, {wait_timeout})
    -- Crash the replica right in the middle of the registration.
    cg.replica.process:kill('KILL')
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert_not(cg.replica.process:is_alive())
    end)
    return master_id
end

g.test_anon_replica_crash_during_register = function(cg)
    local master_id = crash_during_registration(cg)
    cg.replica:restart({box_cfg = {
        replication = {cg.master_uri},
        replication_anon = false,
        election_mode = 'voter',
        instance_name = 'replica',
    }})
    -- The replica started fine and re-registered on the master, which
    -- already has its row committed.
    assert_replica_follows_the_master(cg.replica, master_id)
    wait_for_registration(cg.master, wait_timeout)
    cg.replica:exec(function()
        t.assert_equals(box.info.name, 'replica')
    end)
end

g.test_registration_error_on_restart = function(cg)
    crash_during_registration(cg)
    cg.master:exec(function()
        -- Fail after sending the own _cluster row, before REGISTER completes.
        box.error.injection.set('ERRINJ_RELAY_FINAL_JOIN', true)
    end)
    cg.replica:restart({box_cfg = {
        replication = {cg.master_uri},
        replication_anon = false,
    }}, {wait_until_ready = false})
    t.helpers.retrying({timeout = wait_timeout}, function()
        t.assert_not(cg.replica.process:is_alive())
    end)
    t.assert(cg.replica:grep_log('can\'t initialize storage: ' ..
                                 'Error injection \'relay final join\''))
end

--
-- The recovered registration replays the master's WAL from the replica's
-- recovered vclock. If that range deletes and re-adds the replica's own
-- _cluster row, the row is deleted while box is not configured yet. This must
-- not be treated as eviction (which would kill the appliers and hang the
-- startup): the own-ID clear guard has to rely on box_is_configured(), not on
-- the recovery state.
--
g.test_self_delete_during_recovered_register = function(cg)
    local master_id = crash_during_registration(cg)
    -- Put a delete and a re-add of the replica's own row into the master's WAL
    -- after the replica's recovered vclock but before it restarts. The re-add
    -- uses a new ID so that the reserved-ID check does not reject it when the
    -- whole range is replayed as the final join of a single transaction.
    cg.master:exec(function()
        local _cluster = box.space._cluster
        local replica_row
        local max_id = 0
        for _, tuple in ipairs(_cluster:select()) do
            max_id = math.max(max_id, tuple.id)
            if tuple.uuid ~= box.info.uuid then
                replica_row = tuple
            end
        end
        t.assert_not_equals(replica_row, nil)
        _cluster:delete{replica_row.id}
        _cluster:insert{max_id + 1, replica_row.uuid, replica_row.name}
    end)
    cg.replica:restart({box_cfg = {
        replication = {cg.master_uri},
        replication_anon = false,
        election_mode = 'voter',
        instance_name = 'replica',
    }})
    -- The replayed self-delete must not abort the registration.
    assert_replica_follows_the_master(cg.replica, master_id)
    wait_for_registration(cg.master, wait_timeout)
    cg.replica:exec(function()
        t.assert_not_equals(box.info.id, 0)
        t.assert_equals(box.info.name, 'replica')
    end)
end
