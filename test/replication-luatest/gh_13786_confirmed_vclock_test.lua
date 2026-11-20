local t = require('luatest')
local server = require('luatest.server')
local g = t.group('gh_13786_confirmed_vclock')

g.before_all(function(cg)
    cg.master = server:new({alias = 'master', box_cfg = {
        replication_synchro_quorum = 1,
    }})
    cg.master:start()
    cg.master:exec(function()
        box.ctl.promote()
        box.schema.space.create('s', {is_sync = true}):create_index('pk')
        box.space.s:insert{1}
    end)
end)

g.after_all(function(cg)
    if cg.replica ~= nil then
        cg.replica:drop()
    end
    cg.master:drop()
end)

--
-- Bootstrap restores the owner's confirmation boundary into an initially
-- ownerless queue. A later demotion must not reuse it for owner zero and
-- make the replica reject the next promotion as a split brain.
--
g.test_promote_after_demote = function(cg)
    cg.replica = server:new({alias = 'replica', box_cfg = {
        replication = cg.master.net_box_uri,
        read_only = true,
    }})
    cg.replica:start()
    cg.replica:wait_for_vclock_of(cg.master)
    cg.master:exec(function() box.ctl.demote() end)
    cg.replica:wait_for_vclock_of(cg.master)
    cg.replica:exec(function()
        t.assert_equals(box.info.synchro.queue.owner, 0)
    end)
    local term = cg.master:exec(function()
        box.ctl.promote()
        return box.info.election.term
    end)
    cg.replica:wait_for_vclock_of(cg.master)
    cg.replica:exec(function(term)
        t.assert_equals(box.info.synchro.queue.term, term)
        t.assert_equals(box.info.synchro.queue.owner, 1)
    end, {term})

    local id = cg.replica:get_instance_id()
    cg.replica:drop()
    cg.replica = nil
    cg.master:exec(function(id) box.space._cluster:delete{id} end, {id})
end

--
-- Local snapshot recovery also restores an initially ownerless queue. After
-- demotion, the next snapshot must record a zero confirmation boundary for
-- owner zero. A local promotion alone would reuse the corrupted boundary
-- and would not expose the bug without another replica.
--
g.test_snapshot_recovery = function(cg)
    cg.master:exec(function() box.snapshot() end)
    cg.master:restart()
    cg.master:exec(function()
        local fio = require('fio')
        local xlog = require('xlog')

        box.ctl.demote()
        t.assert_equals(box.info.synchro.queue.owner, 0)
        box.snapshot()
        local snapshots = fio.glob(fio.pathjoin(box.cfg.memtx_dir, '*.snap'))
        table.sort(snapshots)
        local metadata
        for _, row in xlog.pairs(snapshots[#snapshots]) do
            if row.HEADER.type == 'RAFT_PROMOTE' then
                metadata = row.BODY
                break
            end
        end
        t.assert_not_equals(metadata, nil)
        t.assert_equals(metadata[box.iproto.key.REPLICA_ID], 0)
        t.assert_equals(metadata[box.iproto.key.LSN], 0)
        box.ctl.promote()
    end)
end
