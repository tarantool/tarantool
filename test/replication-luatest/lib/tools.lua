--
-- General helpers for the tests working with several instances.
--
local fiber = require('fiber')
local t = require('luatest')
local pp = require('luatest.pp')

local M = {}

-- Shorter than the limit test-run gives to a whole test file. So a hung job
-- fails its test case, and the file is not killed with the cases left in it.
local DEFAULT_TIMEOUT = 60

-- Run the jobs, functions without arguments, each in a fiber of its own, and
-- return when all of them are done. The jobs spending their time in waits run
-- in parallel this way. A failed job fails the call with the job's own error.
function M.run_in_parallel(jobs, timeout)
    timeout = timeout or DEFAULT_TIMEOUT
    local deadline = fiber.clock() + timeout
    local fibers = {}
    local is_failed = false
    local first_err = nil
    for i, job in ipairs(jobs) do
        fibers[i] = fiber.new(function()
            -- The error is caught in the fiber, because join() reports an
            -- error object which is not a box error only as its tostring().
            -- A failed assertion is a table, it would lose its message.
            local ok, err = pcall(job)
            if not ok and not is_failed then
                is_failed = true
                first_err = err
            end
        end)
        fibers[i]:set_joinable(true)
    end
    for _, f in ipairs(fibers) do
        f:join(math.max(0, deadline - fiber.clock()))
        if f:status() ~= 'dead' then
            for _, other in ipairs(fibers) do
                -- A dead fiber can't be cancelled.
                if other:status() ~= 'dead' then
                    other:cancel()
                end
            end
            local msg = ('The parallel jobs are not done in %s seconds')
                :format(timeout)
            if is_failed then
                -- A failed job is the likely reason why the others hang.
                msg = ('%s. The first job error: %s')
                    :format(msg, pp.tostring(first_err))
            end
            t.fail(msg)
        end
    end
    if is_failed then
        error(first_err, 0)
    end
end

function M.for_each_in_parallel(items, func, timeout)
    local jobs = {}
    for _, item in pairs(items) do
        table.insert(jobs, function()
            func(item)
        end)
    end
    M.run_in_parallel(jobs, timeout)
end

-- Point every node of the list at all of them, all the nodes at once. It
-- returns when box.cfg() is done on every node, not when the upstreams are
-- followed. The caller waits for whatever state it expects the connections to
-- end up in, which is not always a healthy mesh.
function M.connect_fullmesh(nodes)
    local uris = {}
    for _, node in pairs(nodes) do
        table.insert(uris, node.net_box_uri)
    end
    M.for_each_in_parallel(nodes, function(node)
        node:update_box_cfg{replication = uris}
    end)
end

-- Reconnect a running full mesh: replication is restarted, not just patched in
-- place.
--
-- The optional cfg is box.cfg options applied as is on every node in between,
-- while there are no replication connections. It is for the options which are
-- not safe to change on live connections, or which all the nodes must have by
-- the time they connect.
--
-- The main case is a long replication timeout, so a test doesn't depend on the
-- heartbeats coming in time. There is no simpler way to get it:
--
-- - It can't be given at the instance start. The bootstrap makes its retries
--   at the same pace.
--
-- - It can't be raised on live connections. A read in flight keeps the
--   disconnect budget it started with, while the heartbeats of the peer
--   already come at the new pace.
--
-- - It can't be raised with a reconnect of one node at a time. A relay started
--   under the old timeout for a peer already on the new one dies on its first
--   wait for an ack.
--
-- A long replication timeout needs a short replication_reconnect_timeout given
-- with it. A subscribe racing with the exit of the old relay is refused as a
-- duplicate connection and is retried after the reconnect timeout, which is the
-- replication timeout by default.
--
function M.reconnect_fullmesh(nodes, cfg)
    M.for_each_in_parallel(nodes, function(node)
        node:update_box_cfg{replication = {}}
    end)
    if cfg ~= nil and next(cfg) ~= nil then
        M.for_each_in_parallel(nodes, function(node)
            node:update_box_cfg(cfg)
        end)
    end
    M.connect_fullmesh(nodes)
end

return M
