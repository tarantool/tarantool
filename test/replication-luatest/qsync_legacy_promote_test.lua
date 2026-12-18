local t = require('luatest')
local luatest_replica_set = require('luatest.replica_set')
local luatest_server = require('luatest.server')
local replica_client = require('test.replication-luatest.lib.replica_client')
local replica_server = require('test.replication-luatest.lib.replica_server')
local qsync = require('test.replication-luatest.lib.qsync_tools')
local tools = require('test.replication-luatest.lib.tools')

-- One real node fed by a server playing the old-version ones.
local g_one_node = t.group('qsync_legacy_promote.one_node')
-- Two real nodes. A server playing an old-version one feeds the first of
-- them, the second gets its rows relayed by the first.
local g_two_nodes = t.group('qsync_legacy_promote.two_nodes')
-- Two real nodes started from the files of an old version.
local g_old_files = t.group('qsync_legacy_promote.old_files')

-- Every wait in the file. Nothing here is expected to take long; a wait
-- running out is a failure, not slowness.
local TIMEOUT = 60

--
-- A PROMOTE of an old Tarantool version has no term map: it tells the term of
-- its origin and nothing about the other nodes. What a node knew about them
-- before depends on how much of the history it has seen - a snapshot of the
-- old version keeps only the queue owner's term, the PROMOTEs replayed from
-- xlogs add their origins' terms one by one. Two healthy nodes would end up
-- with different term maps, and the one knowing more would take a PROMOTE of
-- the other for a split-brain. So such a PROMOTE leaves only its origin's term
-- in the node's term map, the same on every node.
--
-- The old-version nodes are not instances: replicas registered at node 1 by
-- hand, and a server feeding node 1's applier with the rows the test builds
-- the way the old version writes them.
--

local key = box.iproto.key
local rows = replica_server.rows
local setmap = require('internal.utils').setmap

-- enum raft_state.
local RAFT_STATE_FOLLOWER = 1

-- A member of the replica set with no instance behind it: joined to node 1 -
-- a snapshot fetched, then registered - so its id is in _cluster. An origin
-- for the rows the test builds.
local function join_replica(cg)
    local node1_uri = cg.nodes[1].net_box_uri
    local snapshot = replica_client.fetch_snapshot(node1_uri, {
        timeout = TIMEOUT,
    })
    return replica_client.register(node1_uri, {
        uuid = snapshot.uuid,
        vclock = snapshot.vclock,
        timeout = TIMEOUT,
    })
end

-- A PROMOTE as an old version writes it: the term, the previous queue owner
-- and its confirmed LSN. No term map, no confirmed vclock, no flags.
local function build_legacy_promote(opts)
    local promote = rows.promote{
        origin = opts.origin,
        lsn = opts.lsn,
        term = opts.term,
        owner = opts.owner,
        confirm_lsn = opts.confirm_lsn,
    }
    promote.body[key.FLAGS] = nil
    return promote
end

-- A ROLLBACK from opts.origin at opts.lsn: opts.owner's transactions
-- starting from opts.rollback_lsn.
local function build_rollback(opts)
    return {
        header = setmap{
            [key.REQUEST_TYPE] = box.iproto.type.RAFT_ROLLBACK,
            [key.REPLICA_ID] = opts.origin,
            [key.LSN] = opts.lsn,
        },
        body = setmap{
            [key.REPLICA_ID] = opts.owner,
            [key.LSN] = opts.rollback_lsn,
        },
    }
end

-- A Raft message of a follower which is in the given term. A node bumps its
-- term to it, like on a message from a real node.
local function build_raft_term(term)
    return {
        header = setmap{
            [key.REQUEST_TYPE] = box.iproto.type.RAFT,
        },
        body = setmap{
            [box.iproto.raft_key.TERM] = term,
            [box.iproto.raft_key.STATE] = RAFT_STATE_FOLLOWER,
        },
    }
end

-- Wait until the queue is owned by the given node, and check that its term is
-- the only one known.
local function wait_only_owner_term_known(node, owner_id, term)
    node:exec(function(owner_id, term)
        t.helpers.retrying({timeout = _G.TIMEOUT}, function()
            t.assert_equals(box.info.synchro.queue.owner, owner_id)
        end)
        t.assert_equals(box.info.synchro.queue.term, term)
        t.assert_equals(box.info.synchro.term_map, {[owner_id] = term})
    end, {owner_id, term})
end

-- Wait until a PROMOTE of the given node is pending, and check its term and
-- whether it is poisoned.
local function wait_promote_pending(node, origin_id, term, is_poisoned)
    node:exec(function(origin_id, term, is_poisoned)
        t.helpers.retrying({timeout = _G.TIMEOUT}, function()
            local slot = box.info.synchro.nodes[origin_id]
            t.assert_not_equals(slot, nil)
            t.assert_not_equals(slot.promote, nil)
        end)
        local promote = box.info.synchro.nodes[origin_id].promote
        t.assert_equals(promote.term, term)
        t.assert_equals(promote.is_poisoned, is_poisoned)
    end, {origin_id, term, is_poisoned})
end

-- Wait until the given number of transactions are waiting in the queue.
local function wait_queue_len(node, len)
    node:exec(function(len)
        t.helpers.retrying({timeout = _G.TIMEOUT}, function()
            t.assert_equals(box.info.synchro.queue.len, len)
        end)
    end, {len})
end

-- The state node 1 starts a test case with:
-- - term: the term in which it owns the queue;
-- - confirm_lsn: the LSN it has confirmed of its own;
-- - space_id: the id of the test space.
local function get_node1_state(node1)
    return node1:exec(function()
        t.assert_equals(box.info.synchro.queue.term, box.info.election.term)
        t.assert_equals(box.info.synchro.term_map,
                        {[box.info.id] = box.info.election.term})
        return {
            term = box.info.election.term,
            confirm_lsn = box.info.synchro.confirmed_vclock[box.info.id],
            space_id = box.space.s.id,
        }
    end)
end

-- The debug-only box.info.synchro introspection.
g_one_node.before_all(function()
    t.tarantool.skip_if_not_debug()
end)

g_one_node.before_each(function(cg)
    qsync.build_replica_set(cg, {
        replication_timeout = 0.1,
        replication_synchro_quorum = 1,
        replication_synchro_timeout = TIMEOUT,
        election_mode = 'manual',
    }, {node_count = 1, glob_timeout = TIMEOUT})
    local node1 = cg.nodes[1]
    node1:exec(function()
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
        box.schema.space.create('s', {is_sync = true}):create_index('p')
        box.space.s:replace{1}
    end)
    local node2, node3
    tools.run_in_parallel({
        function() node2 = join_replica(cg) end,
        function() node3 = join_replica(cg) end,
    }, TIMEOUT)
    cg.node2_id = node2.instance_id
    cg.node3_id = node3.instance_id
    cg.node2_server = replica_server.new{
        alias = 'node2_server',
        replica_set_id = cg.replica_set.id,
        uuid = node2.uuid,
        instance_id = node2.instance_id,
        timeout = TIMEOUT,
    }
    -- Node 1 follows the server. It sends no heartbeats, the timeout has to
    -- cover the silence.
    cg.node2_server:start()
    node1:update_box_cfg{replication_timeout = TIMEOUT}
    node1:update_box_cfg{replication = {cg.node2_server.uri}}
    cg.session = cg.node2_server:wait_subscribe()
    node1:exec(function(node2_id)
        t.helpers.retrying({timeout = _G.TIMEOUT}, function()
            t.assert_equals(box.info.replication[node2_id].upstream.status,
                            'follow')
        end)
    end, {cg.node2_id})
end)

g_one_node.after_each(function(cg)
    cg.node2_server:stop()
    -- A node with its limbo worker held can't stop.
    pcall(cg.nodes[1].exec, cg.nodes[1], function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', false)
    end)
    tools.drop_replica_set(cg.replica_set, TIMEOUT)
end)

--
-- Node 1 owns the queue and knows its own term. Node 2, of the old version,
-- gets promoted, then node 3 does, also of the old version - its PROMOTE
-- reaches node 1 through node 2. After each of the PROMOTEs node 1 knows only
-- the term of its origin. And each is applied with no error, while node 1
-- knows a term of another node which the PROMOTE says nothing about.
--
-- The queue keeps working through that: each owner makes transactions, node
-- 3's PROMOTE confirms and rolls back the ones of node 2, node 3 confirms its
-- own one.
--
-- The restart makes node 1 replay all of it from its xlog. The outcome is the
-- same as when it came through the replication.
--
g_one_node.test_legacy_promote_leaves_only_its_term = function(cg)
    local node1 = cg.nodes[1]
    local node1_id = node1:get_instance_id()
    local node2_id = cg.node2_id
    local node3_id = cg.node3_id
    local state = get_node1_state(node1)
    local space_id = state.space_id
    local term2 = state.term + 1
    local term3 = term2 + 1

    cg.session:send(build_legacy_promote{
        origin = node2_id,
        lsn = 1,
        term = term2,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
    })
    wait_only_owner_term_known(node1, node2_id, term2)
    -- Node 2 works as the owner: its transactions get into the queue.
    cg.session:send(rows.insert{
        origin = node2_id, lsn = 2, space_id = space_id, tuple = {2},
    })
    cg.session:send(rows.insert{
        origin = node2_id, lsn = 3, space_id = space_id, tuple = {3},
    })
    wait_queue_len(node1, 2)

    -- Node 3's PROMOTE confirms the first transaction of node 2 and rolls
    -- the second one back.
    cg.session:send(build_legacy_promote{
        origin = node3_id,
        lsn = 1,
        term = term3,
        owner = node2_id,
        confirm_lsn = 2,
    })
    wait_only_owner_term_known(node1, node3_id, term3)
    node1:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.s:select(), {{1}, {2}})
    end)
    -- Node 3 works as the owner too: its transaction gets into the queue,
    -- and its CONFIRM is accepted.
    cg.session:send(rows.insert{
        origin = node3_id, lsn = 2, space_id = space_id, tuple = {4},
    })
    wait_queue_len(node1, 1)
    cg.session:send(rows.confirm{
        origin = node3_id, lsn = 3, owner = node3_id, confirm_lsn = 2,
    })
    wait_queue_len(node1, 0)
    node1:exec(function(node2_id)
        t.assert_equals(box.info.replication[node2_id].upstream.status,
                        'follow')
        t.assert_equals(box.space.s:select(), {{1}, {2}, {4}})
    end, {node2_id})

    -- The restart is with the replication of the bootstrap: node 1 alone. It
    -- recovers from its own files, nothing comes from the server again.
    tools.restart(node1, TIMEOUT)
    wait_only_owner_term_known(node1, node3_id, term3)
    node1:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.s:select(), {{1}, {2}, {4}})
    end)
end

--
-- A PROMOTE of the old version says which queue owner it replaces, and that is
-- all it tells about the owner. When node 1 has another owner, the author
-- missed that owner's promotion: a fork. The PROMOTE must be refused, not
-- applied with the unknown owner's transactions rolled back.
--
-- Node 2 replaces node 1 and makes a transaction. Node 3's PROMOTE comes in a
-- newer term, but still replaces node 1.
--
g_one_node.test_legacy_promote_replacing_foreign_owner = function(cg)
    local node1 = cg.nodes[1]
    local node1_id = node1:get_instance_id()
    local node2_id = cg.node2_id
    local node3_id = cg.node3_id
    local state = get_node1_state(node1)
    local term2 = state.term + 1
    local term3 = term2 + 1

    cg.session:send(build_legacy_promote{
        origin = node2_id,
        lsn = 1,
        term = term2,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
    })
    wait_only_owner_term_known(node1, node2_id, term2)
    cg.session:send(rows.insert{
        origin = node2_id, lsn = 2, space_id = state.space_id, tuple = {2},
    })
    wait_queue_len(node1, 1)

    cg.session:send(build_legacy_promote{
        origin = node3_id,
        lsn = 1,
        term = term3,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
    })
    qsync.wait_upstream_split_brain(node1, node2_id,
                                    'made without knowing the owner')
    -- Nothing of the PROMOTE is applied: node 2 is the owner, its
    -- transaction is waiting.
    wait_only_owner_term_known(node1, node2_id, term2)
    node1:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 1)
    end)
end

--
-- A PROMOTE of the old version is applied while a new-format one of another
-- node is waiting for its CONFIRM. The waiting one is superseded, but is kept:
-- its CONFIRM can still come, and must be recognized as a fork.
--
-- Node 2's PROMOTE, the new way, is pending on node 1. Node 3, of the old
-- version, gets promoted in a newer term. Then node 2's CONFIRM comes.
--
g_one_node.test_legacy_promote_over_pending_one = function(cg)
    local node1 = cg.nodes[1]
    local node1_id = node1:get_instance_id()
    local node2_id = cg.node2_id
    local node3_id = cg.node3_id
    local state = get_node1_state(node1)
    local term2 = state.term + 1
    local term3 = term2 + 1

    local node2_promote_lsn = 1
    cg.session:send(rows.promote{
        origin = node2_id,
        lsn = node2_promote_lsn,
        term = term2,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
        confirmed_vclock = setmap{[node1_id] = state.confirm_lsn},
        term_map = setmap{[node1_id] = state.term, [node2_id] = term2},
        wait_ack = true,
    })
    wait_promote_pending(node1, node2_id, term2, false)
    node1:exec(function()
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
    end)

    -- Node 1 is still the owner, so it is the one node 3 replaces.
    cg.session:send(build_legacy_promote{
        origin = node3_id,
        lsn = 1,
        term = term3,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
    })
    wait_only_owner_term_known(node1, node3_id, term3)
    wait_promote_pending(node1, node2_id, term2, true)

    cg.session:send(rows.confirm{
        origin = node2_id,
        lsn = node2_promote_lsn + 1,
        owner = node2_id,
        confirm_lsn = node2_promote_lsn,
    })
    qsync.wait_upstream_split_brain(node1, node2_id,
                                    'reverting the latest confirmed term')
    wait_only_owner_term_known(node1, node3_id, term3)
end

--
-- The wipe of the terms doesn't let a fork through: what a PROMOTE's author
-- must know of the confirmed data is checked apart from the terms.
--
-- Node 2 is promoted the new way and confirms a transaction. Node 3, of the
-- old version, replaces it, and node 2's term is wiped on node 1. Node 4's
-- PROMOTE knows the term of node 3, but nothing of what node 2 has confirmed.
-- With node 2's term still known it would be refused for not knowing the
-- term. Now it is refused for its confirmed vclock.
--
-- A correct node can't make such a PROMOTE: who knows node 3's promotion has
-- got node 2's rows before it.
--
g_one_node.test_legacy_promote_wipe_keeps_vclock_check = function(cg)
    local node1 = cg.nodes[1]
    local node1_id = node1:get_instance_id()
    local node2_id = cg.node2_id
    local node3_id = cg.node3_id
    -- Registered while node 1 is the leader and can write.
    local node4_id = join_replica(cg).instance_id
    local state = get_node1_state(node1)
    local term2 = state.term + 1
    local term3 = term2 + 1
    local term4 = term3 + 1

    -- Node 2: the PROMOTE, its CONFIRM, a transaction, its CONFIRM.
    cg.session:send(rows.promote{
        origin = node2_id,
        lsn = 1,
        term = term2,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
        confirmed_vclock = setmap{[node1_id] = state.confirm_lsn},
        term_map = setmap{[node1_id] = state.term, [node2_id] = term2},
        wait_ack = true,
    })
    wait_promote_pending(node1, node2_id, term2, false)
    cg.session:send(rows.confirm{
        origin = node2_id, lsn = 2, owner = node2_id, confirm_lsn = 1,
    })
    node1:exec(function(node1_id, node2_id, term1, term2)
        t.helpers.retrying({timeout = _G.TIMEOUT}, function()
            t.assert_equals(box.info.synchro.queue.owner, node2_id)
        end)
        t.assert_equals(box.info.synchro.term_map,
                        {[node1_id] = term1, [node2_id] = term2})
    end, {node1_id, node2_id, state.term, term2})
    cg.session:send(rows.insert{
        origin = node2_id, lsn = 3, space_id = state.space_id, tuple = {2},
    })
    wait_queue_len(node1, 1)
    cg.session:send(rows.confirm{
        origin = node2_id, lsn = 4, owner = node2_id, confirm_lsn = 3,
    })
    wait_queue_len(node1, 0)
    local node2_confirm_lsn = node1:exec(function(node2_id)
        t.assert_equals(box.space.s:select(), {{1}, {2}})
        return box.info.synchro.confirmed_vclock[node2_id]
    end, {node2_id})
    t.assert_equals(node2_confirm_lsn, 3)

    -- Node 3 replaces node 2, knowing all it has confirmed.
    cg.session:send(build_legacy_promote{
        origin = node3_id,
        lsn = 1,
        term = term3,
        owner = node2_id,
        confirm_lsn = node2_confirm_lsn,
    })
    wait_only_owner_term_known(node1, node3_id, term3)

    -- Node 4 replaces node 3. Its confirmed vclock has nothing of node 2.
    cg.session:send(rows.promote{
        origin = node4_id,
        lsn = 1,
        term = term4,
        owner = node3_id,
        confirm_lsn = 0,
        confirmed_vclock = setmap{[node1_id] = state.confirm_lsn},
        term_map = setmap{[node3_id] = term3, [node4_id] = term4},
        wait_ack = true,
    })
    wait_promote_pending(node1, node4_id, term4, true)
    cg.session:send(rows.confirm{
        origin = node4_id, lsn = 2, owner = node4_id, confirm_lsn = 1,
    })
    qsync.wait_upstream_split_brain(
        node1, node2_id, 'confirmed vclock from an already processed range')
    wait_only_owner_term_known(node1, node3_id, term3)
    node1:exec(function()
        t.assert_equals(box.space.s:select(), {{1}, {2}})
    end)
end

--
-- The old queue owner rolls back a transaction which a PROMOTE of a newer
-- leader, pending yet, confirms. The owner did it not knowing about the new
-- term: by a timeout. Applied, the ROLLBACK would leave the PROMOTE with
-- nothing to confirm, and its CONFIRM could never be written. The newer
-- leader's decision wins: the ROLLBACK is refused as a split-brain.
--
-- Node 2 owns the queue and has a transaction waiting on node 1. Node 1 gets
-- elected, its PROMOTE is written, and the limbo worker is held before it
-- writes the CONFIRM. Then node 2's ROLLBACK comes.
--
g_one_node.test_rollback_of_txn_confirmed_by_pending_promote = function(cg)
    local node1 = cg.nodes[1]
    local node1_id = node1:get_instance_id()
    local node2_id = cg.node2_id
    local state = get_node1_state(node1)
    local term2 = state.term + 1
    local term1 = term2 + 1

    cg.session:send(build_legacy_promote{
        origin = node2_id,
        lsn = 1,
        term = term2,
        owner = node1_id,
        confirm_lsn = state.confirm_lsn,
    })
    wait_only_owner_term_known(node1, node2_id, term2)
    -- Node 2 tells its term, like a real node would. Without it the
    -- promotion of node 1 would come in the term node 2 has used.
    cg.session:send(build_raft_term(term2))
    node1:wait_for_election_term(term2)
    local txn_lsn = 2
    cg.session:send(rows.insert{
        origin = node2_id, lsn = txn_lsn, space_id = state.space_id,
        tuple = {2},
    })
    wait_queue_len(node1, 1)

    node1:exec(function()
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', true)
    end)
    qsync.promote_start(node1, 'promote1')
    wait_promote_pending(node1, node1_id, term1, false)
    node1:exec(function(node2_id)
        t.assert_equals(box.info.synchro.queue.owner, node2_id)
        t.assert_equals(box.info.synchro.queue.len, 1)
    end, {node2_id})

    cg.session:send(build_rollback{
        origin = node2_id,
        lsn = txn_lsn + 1,
        owner = node2_id,
        rollback_lsn = txn_lsn,
    })
    qsync.wait_upstream_split_brain(node1, node2_id,
                                    'which a pending PROMOTE confirms')
    node1:exec(function()
        t.assert_equals(box.info.synchro.queue.len, 1)
        box.error.injection.set('ERRINJ_TXN_LIMBO_WORKER_DELAY', false)
    end)
    -- The promotion finishes and confirms the transaction.
    local ok, err = qsync.promote_join(node1, 'promote1')
    t.assert(ok, err)
    node1:exec(function(node2_id, term2, term1)
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
        t.assert_equals(box.info.synchro.queue.term, term1)
        t.assert_equals(box.info.synchro.term_map,
                        {[node2_id] = term2, [box.info.id] = term1})
        t.assert_equals(box.info.synchro.queue.len, 0)
        t.assert_equals(box.space.s:select(), {{1}, {2}})
    end, {node2_id, term2, term1})
end

-- The debug-only box.info.synchro introspection.
g_two_nodes.before_all(function()
    t.tarantool.skip_if_not_debug()
end)

g_two_nodes.before_each(function(cg)
    qsync.build_replica_set(cg, {
        replication_timeout = 0.1,
        replication_synchro_quorum = 2,
        replication_synchro_timeout = TIMEOUT,
        election_mode = 'manual',
    }, {node_count = 2, glob_timeout = TIMEOUT})
    local node1, node2 = unpack(cg.nodes)
    node1:exec(function()
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
        box.schema.space.create('s', {is_sync = true}):create_index('p')
        box.space.s:replace{1}
    end)
    -- Node 3 is registered while node 1 is the leader and can write.
    local node3 = join_replica(cg)
    cg.node3_id = node3.instance_id
    tools.wait_sync(cg.nodes)
    node2:exec(function()
        box.ctl.promote()
        t.assert_equals(box.info.synchro.queue.owner, box.info.id)
        box.space.s:replace{2}
    end)
    tools.wait_sync(cg.nodes)
    cg.node3_server = replica_server.new{
        alias = 'node3_server',
        replica_set_id = cg.replica_set.id,
        uuid = node3.uuid,
        instance_id = node3.instance_id,
        timeout = TIMEOUT,
    }
    -- Only node 1 follows the server. The server sends no heartbeats, the
    -- replication timeout of the replica set covers the silence.
    cg.node3_server:start()
    node1:update_box_cfg{
        replication = {node2.net_box_uri, cg.node3_server.uri},
    }
    cg.session = cg.node3_server:wait_subscribe()
    tools.wait_for_all_upstreams_follow(node1)
end)

g_two_nodes.after_each(function(cg)
    cg.node3_server:stop()
    tools.drop_replica_set(cg.replica_set, TIMEOUT)
end)

--
-- Nodes 1 and 2 were promoted one after another, the new way: they both know
-- both terms. Node 3, of the old version, gets promoted after them. Its
-- PROMOTE leaves only node 3's term on both nodes - on node 2 too, where it
-- comes relayed by node 1. A new promotion of node 1 is built on that, gets
-- its votes and acks from node 2, and the queue works.
--
g_two_nodes.test_legacy_promote_after_new_format_ones = function(cg)
    local node1, node2 = unpack(cg.nodes)
    local node1_id = node1:get_instance_id()
    local node2_id = node2:get_instance_id()
    local node3_id = cg.node3_id
    local term2, confirm_lsn = node2:exec(function(node1_id)
        local term = box.info.election.term
        local info = box.info.synchro
        t.assert_equals(info.queue.term, term)
        t.assert_not_equals(info.term_map[node1_id], nil)
        t.assert_equals(info.term_map[box.info.id], term)
        return term, info.confirmed_vclock[box.info.id]
    end, {node1_id})
    local term3 = term2 + 1
    local term4 = term3 + 1

    -- Node 3 bumps the term first, like a real node would. Without it the
    -- next promotion of node 1 would come in the term node 3 has used.
    cg.session:send(build_raft_term(term3))
    for _, node in pairs(cg.nodes) do
        node:wait_for_election_term(term3)
    end
    cg.session:send(build_legacy_promote{
        origin = node3_id,
        lsn = 1,
        term = term3,
        owner = node2_id,
        confirm_lsn = confirm_lsn,
    })
    for _, node in pairs(cg.nodes) do
        wait_only_owner_term_known(node, node3_id, term3)
    end

    tools.wait_sync(cg.nodes)
    node1:exec(function()
        box.ctl.promote()
        box.space.s:replace{3}
    end)
    tools.wait_sync(cg.nodes)
    for _, node in pairs(cg.nodes) do
        node:exec(function(node1_id, node3_id, term3, term4)
            t.helpers.retrying({timeout = _G.TIMEOUT}, function()
                t.assert_equals(box.info.synchro.queue.owner, node1_id)
            end)
            t.assert_equals(box.info.synchro.queue.term, term4)
            t.assert_equals(box.info.synchro.term_map,
                            {[node3_id] = term3, [node1_id] = term4})
            t.assert_equals(box.info.synchro.queue.len, 0)
            t.assert_equals(box.space.s:select(), {{1}, {2}, {3}})
        end, {node1_id, node3_id, term3, term4})
        tools.wait_for_all_upstreams_follow(node)
    end
end

--
-- The files are of a replica set of three nodes on Tarantool 3.10.0, see
-- upgrade/3.10.0/gen.lua. Node n1 was promoted, then n2 was. Node n1 has a
-- snapshot made before that and an xlog with both PROMOTEs. Node n3 has a
-- snapshot made after them: it keeps the queue owner's term only. Node n2 is
-- not started.
--
local OLD_FILES_DIR = 'test/replication-luatest/upgrade/3.10.0'
local N2_UUID = '22222222-0000-4000-8000-000000000002'

-- The debug-only box.info.synchro introspection.
g_old_files.before_all(function()
    t.tarantool.skip_if_not_debug()
end)

g_old_files.before_each(function(cg)
    cg.replica_set = luatest_replica_set:new{}
    local box_cfg = {
        replication = {
            luatest_server.build_listen_uri('n1', cg.replica_set.id),
            luatest_server.build_listen_uri('n3', cg.replica_set.id),
        },
        replication_timeout = 0.1,
        replication_synchro_quorum = 2,
        replication_synchro_timeout = TIMEOUT,
        election_mode = 'manual',
    }
    cg.nodes = {}
    for _, name in ipairs({'n1', 'n3'}) do
        table.insert(cg.nodes, cg.replica_set:build_and_add_server{
            alias = name,
            box_cfg = box_cfg,
            datadir = OLD_FILES_DIR .. '/' .. name,
        })
    end
    cg.replica_set:start()
    -- The helpers take the timeout of the waits inside the nodes from here.
    for _, node in pairs(cg.nodes) do
        node:exec(function(timeout)
            rawset(_G, 'TIMEOUT', timeout)
        end, {TIMEOUT})
        tools.wait_for_all_upstreams_follow(node)
    end
end)

g_old_files.after_each(function(cg)
    tools.drop_replica_set(cg.replica_set, TIMEOUT)
end)

--
-- The nodes are upgraded: restarted on the new version from their own files.
-- Node n1 replays both PROMOTEs, node n3 gets the state from the snapshot.
-- Both must know the same: the term of n2, the queue owner. Then n3 gets
-- promoted, and n1 must follow it. If n1 remembered its own old term, which
-- n3 has no way to know, it would take n3's PROMOTE for a split-brain.
--
g_old_files.test_promote_after_upgrade = function(cg)
    local n1, n3 = unpack(cg.nodes)
    local n1_id = n1:get_instance_id()
    local n3_id = n3:get_instance_id()
    local n2_id, term2 = n3:exec(function(n2_uuid)
        return box.space._cluster.index.uuid:get{n2_uuid}.id,
               box.info.synchro.queue.term
    end, {N2_UUID})
    -- The recovery is over, the state is final.
    for _, node in pairs(cg.nodes) do
        node:exec(function(n2_id, term2)
            t.assert_equals(box.info.synchro.queue.owner, n2_id)
            t.assert_equals(box.info.synchro.queue.term, term2)
            t.assert_equals(box.info.synchro.term_map, {[n2_id] = term2})
            t.assert_equals(box.info.election.term, term2)
            t.assert_equals(box.space.s:select(), {{1}, {2}})
        end, {n2_id, term2})
    end

    n3:exec(function()
        box.ctl.promote()
        box.space.s:replace{3}
    end)
    local term3 = term2 + 1
    n1:wait_for_vclock_of(n3)
    for node, peer_id in pairs({[n1] = n3_id, [n3] = n1_id}) do
        node:exec(function(n2_id, n3_id, term2, term3, upstream_id)
            t.assert_equals(box.info.synchro.queue.owner, n3_id)
            t.assert_equals(box.info.synchro.queue.term, term3)
            t.assert_equals(box.info.synchro.term_map,
                            {[n2_id] = term2, [n3_id] = term3})
            t.assert_equals(box.info.synchro.queue.len, 0)
            t.assert_equals(box.space.s:select(), {{1}, {2}, {3}})
            local upstream = box.info.replication[upstream_id].upstream
            t.assert_equals(upstream.status, 'follow')
        end, {n2_id, n3_id, term2, term3, peer_id})
    end
end
