local replica_set = require('luatest.replica_set')
local server = require('luatest.server')
local t = require('luatest')
local tools = require('test.replication-luatest.lib.tools')

local g = t.group()

--
-- gh-14005: the applier fiber could miss a cancellation which came while the
-- fiber was processing a message of its thread and was in a wait not reacting
-- to the cancel. Like the blocking WAL write of a synchro request. The wakeup
-- of the cancel was spent on that wait. Then the fiber went to sleep until the
-- next message without looking at the flag.
--
-- It could wake up only on the next row or heartbeat from the master, or on a
-- loss of the connection. The one who cancelled it was stuck all this time: a
-- box.cfg() call changing the replication, or the instance shutdown.
--
g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.replica_set = replica_set:new{}
    local box_cfg = {
        replication = {
            server.build_listen_uri('master', cg.replica_set.id),
            server.build_listen_uri('replica', cg.replica_set.id),
        },
        replication_timeout = 0.1,
        -- The master confirms its synchronous transactions alone.
        replication_synchro_quorum = 1,
        replication_synchro_timeout = 60,
        election_mode = 'off',
    }
    cg.master = cg.replica_set:build_and_add_server{
        alias = 'master',
        box_cfg = box_cfg,
    }
    cg.replica = cg.replica_set:build_and_add_server{
        alias = 'replica',
        box_cfg = box_cfg,
    }
    cg.replica_set:start()
    cg.replica_set:wait_for_fullmesh()
    -- The master must not wake the applier of the replica up with a heartbeat
    -- during the test. And the applier must not lose the connection by a
    -- timeout.
    tools.reconnect_fullmesh({cg.master, cg.replica}, {
        replication_timeout = 1000,
        replication_reconnect_timeout = 0.1,
    })
    cg.replica_set:wait_for_fullmesh()
    -- The replica follows only the master. So the replication reset in the
    -- test has exactly one applier to stop, and it is stopped first.
    cg.replica:update_box_cfg{replication = {cg.master.net_box_uri}}
    cg.master:exec(function()
        box.ctl.promote()
        box.schema.space.create('s', {is_sync = true}):create_index('p')
    end)
    cg.replica:wait_for_vclock_of(cg.master)
end)

g.after_each(function(cg)
    pcall(cg.replica.exec, cg.replica, function()
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
    end)
    cg.replica_set:drop()
end)

g.test_cancel_during_synchro_request_write = function(cg)
    local master_id = cg.master:get_instance_id()
    cg.replica:exec(function()
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
    end)
    -- The replica gets the transaction and its CONFIRM.
    cg.master:exec(function()
        box.space.s:replace{1}
    end)
    cg.replica:exec(function(master_id)
        -- The applier writes the CONFIRM in a blocking way, and keeps the
        -- synchro queue busy meanwhile. The write is stuck in the WAL.
        t.helpers.retrying({timeout = 60}, function()
            t.assert(box.info.synchro.queue.busy)
        end)
        -- Reset the replication. It cancels the applier and waits for its
        -- exit. The upstream is removed right before that with no yields in
        -- between, so its absence means the cancel is delivered.
        local f = require('fiber').new(function()
            box.cfg{replication = {}}
        end)
        f:set_joinable(true)
        t.helpers.retrying({timeout = 60}, function()
            t.assert_equals(box.info.replication[master_id].upstream, nil)
        end)
        -- The write ends. The applier has nothing more to receive, and must
        -- notice the cancel on its own.
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local ok, err = f:join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        t.assert_equals(box.space.s:select(), {{1}})
    end, {master_id})
end
