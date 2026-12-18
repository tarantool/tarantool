--
-- General helpers for the tests working with several instances.
--
-- The code running inside the servers takes its timeout from _G.TIMEOUT, set
-- by build_replica_set() when asked, or by the test itself.
--
local fiber = require('fiber')
local replica_link = require('test.replication-luatest.lib.replica_link')
local replica_set = require('luatest.replica_set')
local server = require('luatest.server')
local t = require('luatest')

local M = {}

local DEFAULT_TIMEOUT = 600

-- The pause between the checks of a wait. What the tests wait for happens in
-- about a millisecond, usually right after the first check, and the default
-- pause of 0.1 seconds, taken dozens of times, was most of a test's run time.
M.RETRY_DELAY = 0.01

-- The waits of the test itself, in this process, get the short pause as their
-- default as soon as the module is loaded.
assert(t.helpers.RETRYING_DELAY ~= nil)
t.helpers.RETRYING_DELAY = M.RETRY_DELAY

-- Set what the code running inside the server relies on: _G.TIMEOUT and the
-- short pause between the checks of a wait. A restart loses both.
local function set_globals(node, glob_timeout)
    node:exec(function(timeout, retry_delay)
        rawset(_G, 'TIMEOUT', timeout)
        assert(t.helpers.RETRYING_DELAY ~= nil)
        t.helpers.RETRYING_DELAY = retry_delay
    end, {glob_timeout, M.RETRY_DELAY})
end

-- Run the jobs, functions without arguments, each in a fiber of its own, and
-- return when all of them are done. The jobs spending their time in waits run
-- in parallel this way. If some jobs fail, the error of the first of them in
-- the list is raised, after all the jobs are done.
--
-- The timeout bounds the whole run, 10 minutes by default. When it runs out,
-- the jobs still running are cancelled and an error is raised.
function M.run_in_parallel(jobs, timeout)
    timeout = timeout or DEFAULT_TIMEOUT
    local deadline = fiber.clock() + timeout
    local fibers = {}
    for i, job in ipairs(jobs) do
        fibers[i] = fiber.new(job)
        fibers[i]:set_joinable(true)
    end
    local first_err = nil
    for _, f in ipairs(fibers) do
        local ok, err = f:join(math.max(0, deadline - fiber.clock()))
        if f:status() ~= 'dead' then
            for _, other in ipairs(fibers) do
                -- A dead fiber can't be cancelled.
                if other:status() ~= 'dead' then
                    other:cancel()
                end
            end
            error(string.format('The parallel jobs are not done in %s ' ..
                                'seconds', timeout))
        end
        if not ok and first_err == nil then
            first_err = err
        end
    end
    if first_err ~= nil then
        error(first_err)
    end
end

-- Call func(item) for each item of the list, all the calls in parallel, see
-- run_in_parallel(). The timeout is the one of run_in_parallel().
function M.for_each_in_parallel(items, func, timeout)
    local jobs = {}
    for _, item in pairs(items) do
        table.insert(jobs, function()
            func(item)
        end)
    end
    M.run_in_parallel(jobs, timeout)
end

-- Drop the replica set like replica_set:drop() does, but with all the servers
-- stopping at once, not one after another. The timeout is the one of
-- run_in_parallel().
function M.drop_replica_set(replica_set, timeout)
    M.for_each_in_parallel(replica_set.servers, function(server)
        server:drop()
    end, timeout)
end

-- Point every node of the list at all of them, all the nodes at once. No
-- waiting: the caller knows what the connections are to bring.
function M.connect_fullmesh(nodes)
    local uris = {}
    for _, node in pairs(nodes) do
        table.insert(uris, node.net_box_uri)
    end
    M.for_each_in_parallel(nodes, function(node)
        node:update_box_cfg{replication = uris}
    end)
end

-- Reconnect a running full mesh with new timeouts: opts.timeout becomes
-- replication_timeout, opts.reconnect_timeout becomes
-- replication_reconnect_timeout. In the only order that works: close the
-- replication on every node, set the timeouts on every node, reconnect the
-- mesh. A read in flight keeps the disconnect budget it started with, while
-- the heartbeats of the peer already come at the new pace - so the raise
-- needs fresh connections. And a relay started under the old timeout for a
-- peer already on the new one dies on its first wait for an ack - so both
-- ends raise before any connection is made. The reconnect timeout is to be
-- short: a subscribe racing the old relay's exit is refused as a duplicate
-- connection and must be retried soon. Each of the three steps is done on all
-- the nodes at once. No waiting: the caller waits for the mesh.
function M.reconnect_fullmesh(nodes, opts)
    assert(opts.timeout ~= nil)
    assert(opts.reconnect_timeout ~= nil)
    M.for_each_in_parallel(nodes, function(node)
        node:update_box_cfg{replication = {}}
    end)
    M.for_each_in_parallel(nodes, function(node)
        node:update_box_cfg{
            replication_timeout = opts.timeout,
            replication_reconnect_timeout = opts.reconnect_timeout,
        }
    end)
    M.connect_fullmesh(nodes)
end

-- A full mesh of opts.node_count nodes, node1..nodeN, each configured with
-- box_cfg plus the replication list. The nodes are in cg.nodes, the set is
-- cg.replica_set.
--
-- opts.glob_timeout is set on every node as _G.TIMEOUT.
--
-- The mesh gets the replication timeout opts.replication_timeout, 1000 by
-- default - one never meant to fire. The tests hold acks and WAL writes, and
-- the silence must not break a connection. The bootstrap can't use the huge
-- timeout right away - its retries would be as rare - so the mesh is rebuilt
-- with it after the bootstrap, see reconnect_fullmesh(). The bootstrap's
-- box_cfg.replication_timeout stays as the reconnect timeout.
function M.build_replica_set(cg, box_cfg, opts)
    assert(opts.glob_timeout ~= nil)
    local replication_timeout = opts.replication_timeout or 1000
    cg.replica_set = replica_set:new{}
    box_cfg = table.copy(box_cfg)
    box_cfg.replication = {}
    for i = 1, opts.node_count do
        table.insert(box_cfg.replication,
                     server.build_listen_uri('node' .. i, cg.replica_set.id))
    end
    cg.nodes = {}
    for i = 1, opts.node_count do
        cg.nodes[i] = cg.replica_set:build_and_add_server{
            alias = 'node' .. i,
            box_cfg = box_cfg,
        }
    end
    cg.replica_set:start()
    cg.replica_set:wait_for_fullmesh{delay = M.RETRY_DELAY}
    M.for_each_in_parallel(cg.nodes, function(node)
        set_globals(node, opts.glob_timeout)
    end, opts.glob_timeout)
    M.reconnect_fullmesh(cg.nodes, {
        timeout = replication_timeout,
        reconnect_timeout = box_cfg.replication_timeout,
    })
    cg.replica_set:wait_for_fullmesh{delay = M.RETRY_DELAY}
    -- A restart starts the node with the server object's box_cfg, which the
    -- box.cfg() calls above don't touch: a restarted node must come back with
    -- the timeouts of the mesh, not the bootstrap's.
    for _, node in pairs(cg.nodes) do
        node.box_cfg.replication_timeout = replication_timeout
        node.box_cfg.replication_reconnect_timeout =
            box_cfg.replication_timeout
    end
end

-- Restart the node and set on it again what build_replica_set() did and the
-- restart lost: glob_timeout as _G.TIMEOUT and the pause between the checks
-- of a wait.
function M.restart(node, glob_timeout)
    node:restart()
    set_globals(node, glob_timeout)
end

-- A started link for the downstream node to replicate from the upstream node
-- through, both given by their numbers in cg.nodes, with the given default
-- timeout of its waits. The test keeps the link and stops it after itself.
function M.make_link(cg, downstream, upstream, timeout)
    local link = replica_link.new{
        upstream = cg.nodes[upstream].net_box_uri,
        alias = string.format('link_%d_from_%d', downstream, upstream),
        replica_set_id = cg.replica_set.id,
        timeout = timeout,
    }
    link:start()
    return link
end

-- Wait until every node of the list has the rows of every other one. All the
-- nodes wait at once.
function M.wait_sync(nodes)
    M.for_each_in_parallel(nodes, function(node)
        for _, other in pairs(nodes) do
            node:wait_for_vclock_of(other)
        end
    end)
end

-- Wait until every applier of the node is following. A replication
-- reconfiguration returns with the new upstreams connected, not yet synced.
function M.wait_for_all_upstreams_follow(node)
    node:exec(function(retry_delay)
        assert(_G.TIMEOUT ~= nil)
        t.helpers.retrying({
            timeout = _G.TIMEOUT, delay = retry_delay,
        }, function()
            for _, replica in pairs(box.info.replication) do
                if replica.upstream ~= nil then
                    t.assert_equals(replica.upstream.status, 'follow')
                end
            end
        end)
    end, {M.RETRY_DELAY})
end

-- Check that every applier of the node is following - nothing got refused.
function M.assert_all_upstreams_follow(node)
    node:exec(function()
        for id, replica in pairs(box.info.replication) do
            if id ~= box.info.id then
                t.assert_equals(replica.upstream.status, 'follow')
            end
        end
    end)
end

return M
