local replica_set = require('luatest.replica_set')
local server = require('luatest.server')
local t = require('luatest')
local tools = require('test.replication-luatest.lib.tools')

local g = t.group()

--
-- An asynchronous transaction has to go through the synchro queue when the
-- queue is not empty. It waits there for the synchronous ones before it, and
-- its row gets the WAIT_SYNC flag. The tests pin what happens to such a
-- transaction when the queue owner changes.
--
-- Two rules are involved:
--
-- - A node having the transaction in its queue commits it as soon as all the
--   synchronous transactions before it are confirmed. No matter whether by a
--   CONFIRM of the old owner or by a PROMOTE of the new one.
--
-- - A node receiving the row of the transaction after the PROMOTE turns it
--   into a NOP, like any row of an old term having WAIT_SYNC.
--
-- The rules agree while the new owner has the transaction at the moment of its
-- promotion. Otherwise they don't, and this is a PROBLEM. A HIDDEN DATA FORK.
-- Technically, various data forks can happen with asynchronous replication too,
-- since it has no commit ordering enforcement on transactions coming from
-- different nodes, but the synchronous replication in this sense is also
-- helpless, at least in its current shape. The tests simply demonstrate it.
--
g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.replica_set = replica_set:new{}
    cg.replication = {
        server.build_listen_uri('node1', cg.replica_set.id),
        server.build_listen_uri('node2', cg.replica_set.id),
    }
    local box_cfg = {
        replication = cg.replication,
        replication_timeout = 0.1,
        replication_synchro_quorum = 2,
        replication_synchro_timeout = 60,
        -- Node 2 has to be promoted without the vote of node 1. Node 1
        -- wouldn't give it when its journal is longer.
        election_mode = 'off',
    }
    -- Node 1 - the first owner of the queue. Writes the transactions, and
    -- applies the new owner's PROMOTE in the end.
    cg.node1 = cg.replica_set:build_and_add_server{
        alias = 'node1',
        box_cfg = box_cfg,
    }
    -- Node 2 - the second owner. Takes the queue over having a part of node 1's
    -- journal or all of it.
    cg.node2 = cg.replica_set:build_and_add_server{
        alias = 'node2',
        box_cfg = box_cfg,
    }
    cg.replica_set:start()
    cg.replica_set:wait_for_fullmesh()
    -- Rule out the reconnects. The tests take downstream.vclock of node 2 on
    -- node 1 as a sign of its ack being counted. A reconnect puts the vclock of
    -- the SUBSCRIBE request there as well, and that one is not an ack.
    tools.reconnect_fullmesh({cg.node1, cg.node2}, {
        replication_timeout = 60,
        replication_reconnect_timeout = 0.1,
    })
    cg.replica_set:wait_for_fullmesh()
    cg.node1:exec(function()
        rawset(_G, 'fiber', require('fiber'))
        box.ctl.promote()
        box.schema.space.create('s', {is_sync = true}):create_index('p')
        box.schema.space.create('a'):create_index('p')
    end)
    cg.node2:wait_for_vclock_of(cg.node1)
end)

g.after_each(function(cg)
    -- The injection must be dropped explicitly. A frozen limbo worker doesn't
    -- react to the fiber cancellation, so an instance left with the injection
    -- on would hang on shutdown.
    pcall(cg.node1.exec, cg.node1, function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', false)
    end)
    cg.replica_set:drop()
end)

--
-- The new owner has the asynchronous transaction. Its PROMOTE confirms the
-- synchronous one, and that commits the asynchronous one on both nodes.
--
-- Good expected behaviour.
--
g.test_new_owner_has_async_txn = function(cg)
    local node2_id = cg.node2:get_instance_id()
    -- Freeze the CONFIRM writing on node 1, so the transactions stay in the
    -- queue even after gathering the quorum. The first one is synchronous. The
    -- second one is asynchronous and waits for the first one.
    local lsn = cg.node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', true)
        local f = _G.fiber.create(function() box.space.s:replace{1} end)
        f:set_joinable(true)
        rawset(_G, 'txn1_fiber', f)
        f = _G.fiber.create(function() box.space.a:replace{2} end)
        f:set_joinable(true)
        rawset(_G, 'txn2_fiber', f)
        box.ctl.wal_sync()
        t.assert_equals(box.info.synchro.queue.len, 2)
        return box.info.lsn
    end)
    -- Node 2 has both transactions in its journal and in the queue.
    cg.node2:wait_for_vclock_of(cg.node1)
    cg.node2:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 2)
    end)
    -- Node 2 takes the queue over.
    cg.node2:exec(function()
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end)
    cg.node1:wait_for_vclock_of(cg.node2)
    cg.node1:exec(function(lsn, node2_id)
        local ok, err = rawget(_G, 'txn1_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        ok, err = rawget(_G, 'txn2_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        t.assert_equals(box.info.lsn, lsn)
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.info.synchro.queue.owner, node2_id)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end, {lsn, node2_id})
end

--
-- The old owner can confirm the synchronous transaction on its own. That
-- commits the asynchronous one behind it too. The CONFIRM might not reach the
-- new owner before its promotion. Then the new owner still has both
-- transactions pending, and can't know they are committed already. Its PROMOTE
-- has to do the same as the CONFIRM did.
--
-- Good expected behaviour.
--
g.test_old_owner_confirms_async_txn_first = function(cg)
    local node1_id = cg.node1:get_instance_id()
    local node2_id = cg.node2:get_instance_id()
    -- Freeze the CONFIRM writing on node 1, so the transactions stay in the
    -- queue even after gathering the quorum. The first one is synchronous. The
    -- second one is asynchronous and waits for the first one.
    local lsn = cg.node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', true)
        local f = _G.fiber.create(function() box.space.s:replace{1} end)
        f:set_joinable(true)
        rawset(_G, 'txn1_fiber', f)
        f = _G.fiber.create(function() box.space.a:replace{2} end)
        f:set_joinable(true)
        rawset(_G, 'txn2_fiber', f)
        box.ctl.wal_sync()
        t.assert_equals(box.info.synchro.queue.len, 2)
        return box.info.lsn
    end)
    -- Node 2 has both transactions in its journal and in the queue.
    cg.node2:wait_for_vclock_of(cg.node1)
    cg.node2:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 2)
    end)
    -- Node 1 needs the ack of node 2 for the quorum. It has to arrive before
    -- node 2 stops following node 1.
    cg.node1:exec(function(lsn, node1_id, node2_id)
        t.helpers.retrying({timeout = 60}, function()
            local downstream = box.info.replication[node2_id].downstream
            t.assert_ge(downstream.vclock[node1_id], lsn)
        end)
    end, {lsn, node1_id, node2_id})
    -- Node 2 stops following node 1, so it doesn't get the CONFIRM.
    cg.node2:update_box_cfg{replication = {}}
    -- Node 1 confirms the first transaction. The second one is committed
    -- along with it.
    cg.node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', false)
        local ok, err = rawget(_G, 'txn1_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        ok, err = rawget(_G, 'txn2_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        t.assert_equals(box.info.synchro.queue.len, 0)
    end)
    -- Node 2 takes the queue over, still having both transactions pending.
    cg.node2:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 2)
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end)
    cg.node1:wait_for_vclock_of(cg.node2)
    cg.node1:exec(function(node2_id)
        t.assert_equals(box.info.synchro.queue.owner, node2_id)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end, {node2_id})
end

--
-- gh-13987.
--
-- A known problem. The new owner doesn't have the asynchronous transaction.
-- Node 1 commits it by the first rule, node 2 turns it into a NOP by the second
-- one. Node 1 ends up with data which node 2 doesn't have, and nothing reports
-- it.
--
-- It can't be solved by node 1 rolling the transaction back on the PROMOTE.
-- Node 1 could have committed it before, with its own CONFIRM, like in the next
-- test. And a node having the transaction can't tell from the PROMOTE whether
-- the new owner has it too.
--
-- BAD UNEXPECTED BEHAVIOUR. But it is what it is at the moment.
--
g.test_new_owner_lacks_async_txn = function(cg)
    local node2_id = cg.node2:get_instance_id()
    -- Freeze the CONFIRM writing on node 1, so the first transaction stays in
    -- the queue even after gathering the quorum. It is written to the WAL of
    -- both nodes.
    local lsn = cg.node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', true)
        local f = _G.fiber.create(function() box.space.s:replace{1} end)
        f:set_joinable(true)
        rawset(_G, 'txn1_fiber', f)
        box.ctl.wal_sync()
        t.assert_equals(box.info.synchro.queue.len, 1)
        return box.info.lsn
    end)
    cg.node2:wait_for_vclock_of(cg.node1)
    -- Node 2 stops following node 1, so it doesn't get the next transaction.
    cg.node2:update_box_cfg{replication = {}}
    -- Transaction 2 is asynchronous. The queue is not empty, so it has to go
    -- through the queue. The queue is not full, so it is written to the WAL of
    -- node 1 right away, and then waits for the first transaction.
    cg.node1:exec(function(lsn)
        local f = _G.fiber.create(function() box.space.a:replace{2} end)
        f:set_joinable(true)
        rawset(_G, 'txn2_fiber', f)
        box.ctl.wal_sync()
        t.assert_equals(box.info.lsn, lsn + 1)
        t.assert_equals(box.info.synchro.queue.len, 2)
    end, {lsn})
    -- Node 2 takes the queue over, having only the first transaction.
    cg.node2:exec(function()
        box.ctl.promote()
    end)
    cg.node1:wait_for_vclock_of(cg.node2)
    -- Node 1 commits both transactions.
    cg.node1:exec(function(lsn, node2_id)
        local ok, err = rawget(_G, 'txn1_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        ok, err = rawget(_G, 'txn2_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        t.assert_equals(box.info.lsn, lsn + 1)
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.info.synchro.queue.owner, node2_id)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end, {lsn, node2_id})
    -- Node 2 gets the row of the second transaction now. It is a row of an old
    -- term having WAIT_SYNC, so node 2 turns it into a NOP.
    cg.node2:update_box_cfg{replication = cg.replication}
    cg.node2:wait_for_vclock_of(cg.node1)
    cg.node2:exec(function()
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {})
    end)
end

--
-- gh-13987.
--
-- The same problem, but the PROMOTE takes no part in it. The new owner doesn't
-- have the asynchronous transaction, and node 1 commits it with its own CONFIRM
-- before the PROMOTE is even written. The PROMOTE finds an empty queue on
-- node 1. Node 2 still turns the row into a NOP later.
--
-- BAD UNEXPECTED BEHAVIOUR. But it is what it is at the moment.
--
g.test_new_owner_lacks_confirmed_async_txn = function(cg)
    local node1_id = cg.node1:get_instance_id()
    local node2_id = cg.node2:get_instance_id()
    -- Freeze the CONFIRM writing on node 1, so the first transaction stays in
    -- the queue even after gathering the quorum. It is written to the WAL of
    -- both nodes.
    local lsn = cg.node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', true)
        local f = _G.fiber.create(function() box.space.s:replace{1} end)
        f:set_joinable(true)
        rawset(_G, 'txn1_fiber', f)
        box.ctl.wal_sync()
        t.assert_equals(box.info.synchro.queue.len, 1)
        return box.info.lsn
    end)
    cg.node2:wait_for_vclock_of(cg.node1)
    -- Node 1 needs the ack of node 2 for the quorum. It has to arrive before
    -- node 2 stops following node 1.
    cg.node1:exec(function(lsn, node1_id, node2_id)
        t.helpers.retrying({timeout = 60}, function()
            local downstream = box.info.replication[node2_id].downstream
            t.assert_ge(downstream.vclock[node1_id], lsn)
        end)
    end, {lsn, node1_id, node2_id})
    -- Node 2 stops following node 1, so it gets neither the next transaction
    -- nor the CONFIRM.
    cg.node2:update_box_cfg{replication = {}}
    -- Transaction 2 is asynchronous and waits for the first one in the queue.
    -- Then node 1 confirms the first transaction, and the second one is
    -- committed along with it.
    cg.node1:exec(function(lsn)
        local f = _G.fiber.create(function() box.space.a:replace{2} end)
        f:set_joinable(true)
        box.ctl.wal_sync()
        t.assert_equals(box.info.lsn, lsn + 1)
        t.assert_equals(box.info.synchro.queue.len, 2)
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', false)
        local ok, err = rawget(_G, 'txn1_fiber'):join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        ok, err = f:join(60)
        t.assert_equals(err, nil)
        t.assert(ok)
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.a:select(), {{2}})
    end, {lsn})
    -- Node 2 takes the queue over, having only the first transaction.
    cg.node2:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 1)
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.len, 0)
    end)
    -- Node 1 has nothing to confirm or to roll back by the PROMOTE.
    cg.node1:wait_for_vclock_of(cg.node2)
    cg.node1:exec(function(node2_id)
        t.assert_equals(box.info.synchro.queue.owner, node2_id)
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {{2}})
    end, {node2_id})
    -- Node 2 gets the row of the second transaction now. It is a row of an old
    -- term having WAIT_SYNC, so node 2 turns it into a NOP.
    cg.node2:update_box_cfg{replication = cg.replication}
    cg.node2:wait_for_vclock_of(cg.node1)
    cg.node2:exec(function()
        t.assert_equals(box.space.s:select(), {{1}})
        t.assert_equals(box.space.a:select(), {})
    end)
end
