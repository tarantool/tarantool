--
-- Helpers for the tests of VRaft - the elections and the limbo: a replica set
-- built for stepping through promotions, promotions stopped at a chosen WAL
-- write, and the waits for the outcomes.
--
-- The code running inside the servers takes its timeout from _G.TIMEOUT, set
-- by build_replica_set() when asked, or by the test itself.
--
local t = require('luatest')
local tools = require('test.replication-luatest.lib.tools')

local M = {}

local RETRY_DELAY = tools.RETRY_DELAY

-- Let the blocked WAL writes of the node through one by one until the synchro
-- queue is busy with a write stuck in the WAL. The WAL delay must be armed
-- before the call. The same as the server's
-- play_wal_until_synchro_queue_is_busy(), but with the short pause between
-- the checks.
local function play_wal_until_queue_is_busy(node)
    node:exec(function(retry_delay)
        assert(_G.TIMEOUT ~= nil)
        while true do
            t.helpers.retrying({
                timeout = _G.TIMEOUT, delay = retry_delay,
            }, function()
                t.assert(box.error.injection.get('ERRINJ_WAL_DELAY'))
            end)
            if box.info.synchro.queue.busy then
                return
            end
            box.error.injection.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
        end
    end, {RETRY_DELAY})
end

-- The replica set of tools.build_replica_set(), with the same arguments. With
-- elections on the set starts leaderless: an active leader doesn't issue new
-- PROMOTEs.
function M.build_replica_set(cg, box_cfg, opts)
    tools.build_replica_set(cg, box_cfg, opts)
    if box_cfg.election_mode == nil or box_cfg.election_mode == 'off' then
        return
    end
    tools.for_each_in_parallel(cg.nodes, function(node)
        node:exec(function()
            if box.info.election.state == 'leader' then
                box.ctl.demote()
            end
        end)
    end, opts.glob_timeout)
    tools.for_each_in_parallel(cg.nodes, function(node)
        t.helpers.retrying({
            timeout = opts.glob_timeout, delay = RETRY_DELAY,
        }, function()
            t.assert_equals(node:exec(function()
                return box.info.election.leader
            end), 0)
        end)
    end, opts.glob_timeout)
end

-- Start a promotion in a fiber. The fiber is kept in the server's global of
-- the given name, for promote_join() to join it.
function M.promote_start(node, fiber_name)
    node:exec(function(fiber_name)
        local f = require('fiber').new(box.ctl.promote)
        f:set_joinable(true)
        rawset(_G, fiber_name, f)
    end, {fiber_name})
end

-- Start a promotion whose PROMOTE gets blocked in the WAL. The new term is
-- broadcast right away nonetheless.
function M.promote_start_wal_blocked(node, fiber_name)
    node:exec(function()
        box.error.injection.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
    end)
    M.promote_start(node, fiber_name)
    play_wal_until_queue_is_busy(node)
end

-- Start a promotion whose PROMOTE lands and gets replicated, while its CONFIRM
-- gets blocked in the WAL. The WAL writes are let through one by one until the
-- own pending PROMOTE appears and the CONFIRM is being written: the worker
-- holds the limbo latch for the write, and the write is stuck in the WAL. A
-- stray row blocked ahead of it keeps it stuck as well.
function M.promote_start_blocked_at_confirm(node, fiber_name)
    node:exec(function()
        box.error.injection.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
    end)
    M.promote_start(node, fiber_name)
    node:exec(function(retry_delay)
        assert(_G.TIMEOUT ~= nil)
        while true do
            t.helpers.retrying({
                timeout = _G.TIMEOUT, delay = retry_delay,
            }, function()
                t.assert(box.error.injection.get('ERRINJ_WAL_DELAY'))
            end)
            if box.info.synchro.nodes[box.info.id] ~= nil and
               box.info.synchro.nodes[box.info.id].promote ~= nil and
               box.info.synchro.queue.busy then
                return
            end
            box.error.injection.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
        end
    end, {RETRY_DELAY})
end

-- Finish the promotion started by one of the functions above, in the fiber of
-- the given name. Return ok, err as the join does - the promotion's result
-- and its error. The WAL sync makes sure all the promotion's rows have landed
-- even when the promotion gave up earlier.
function M.promote_join(node, fiber_name)
    return node:exec(function(fiber_name)
        assert(_G.TIMEOUT ~= nil)
        local ok, err = rawget(_G, fiber_name):join(_G.TIMEOUT)
        rawset(_G, fiber_name, nil)
        box.ctl.wal_sync()
        return ok, err
    end, {fiber_name})
end

-- Release the blocked WAL write and finish the promotion, like
-- promote_join().
function M.promote_join_at_wal_release(node, fiber_name)
    node:exec(function()
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
    end)
    return M.promote_join(node, fiber_name)
end

-- Wait until the applier from the given upstream stops with a split-brain
-- error carrying the message. A stopped applier doesn't restart on its own, so
-- a wrong error is final - no point in waiting for it to change.
function M.wait_upstream_split_brain(node, upstream_id, message)
    node:exec(function(upstream_id, message, retry_delay)
        assert(_G.TIMEOUT ~= nil)
        t.helpers.retrying({
            timeout = _G.TIMEOUT, delay = retry_delay,
        }, function()
            local upstream = box.info.replication[upstream_id].upstream
            t.assert_equals(upstream.status, 'stopped')
        end)
        local upstream = box.info.replication[upstream_id].upstream
        t.assert_str_contains(upstream.message, 'Split-Brain')
        t.assert_str_contains(upstream.message, message)
    end, {upstream_id, message, RETRY_DELAY})
end

return M
