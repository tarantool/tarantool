local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_each(function(cg)
    cg.server = server:new({
        env = {TARANTOOL_RUN_BEFORE_BOX_CFG = [[
            require('compat').replication_synchro_timeout = 'new'
        ]]},
    })
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_local_nop_in_pending_transaction = function(cg)
    cg.server:exec(function()
        box.ctl.promote()
        local s = box.schema.space.create('sync', {is_sync = true})
        s:create_index('pk')
        local l = box.schema.space.create('local', {is_local = true})
        l:create_index('pk')
        l:insert{1}
        -- Returning the old tuple cancels the replacement of key 1, but leave
        -- a local NOP in WAL. Key 2 is unaffected by this trigger.
        l:before_replace(function(old, new)
            if new[1] == 1 then return old end
            return new
        end)
        box.snapshot()
        box.cfg{
            replication_synchro_quorum = 2,
            txn_synchro_timeout = 0.01,
        }
        t.assert_error_covers({code = box.error.SYNC_TIMEOUT}, s.insert, s, {1})
        box.begin()
        l:replace{1, 'ignored'}
        -- A transaction containing only NOPs bypasses limbo. Keep a real
        -- change so this local transaction waits behind the synchronous one,
        -- and recovery reaches the TXN_WAIT_SYNC branch of
        -- txn_on_journal_write().
        l:replace{2}
        t.assert_error_covers({code = box.error.SYNC_TIMEOUT}, box.commit)
        t.assert_equals(box.info.synchro.queue.len, 2)
        -- The global LSN must exceed the local LSN. If recovery misclassifies
        -- the NOP as global, its local LSN makes the global ACK movebackwards.
        t.assert_gt(box.info.vclock[box.info.id], box.info.vclock[0])
    end)
    cg.server:restart({box_cfg = {
        memtx_use_mvcc_engine = true,
        replication_synchro_quorum = 2,
    }})
    cg.server:exec(function()
        -- The local NOP must not acknowledge the global synchronous LSN.
        t.assert_equals(box.info.synchro.queue.len, 2)
        local tuples = box.atomic({txn_isolation = 'read-committed'}, function()
            return {box.space.sync:select{}, box.space['local']:select{}}
        end)
        t.assert_equals(tuples, {{{1}}, {{1}, {2}}})
    end)
end
