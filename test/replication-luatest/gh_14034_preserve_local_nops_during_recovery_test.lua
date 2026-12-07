local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_each(function(cg)
    cg.server = server:new()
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
        local l = box.schema.space.create('loc', {is_local = true})
        l:create_index('pk')
        l:insert{1}
        -- Returning the old tuple cancels the replacement of key 1, but leaves
        -- a local NOP in WAL. Key 2 is unaffected by this trigger.
        l:before_replace(function(old, new)
            if new[1] == 1 then return old end
            return new
        end)
        box.snapshot()
        box.cfg{replication_synchro_quorum = 2}
        box.begin()
        s:insert{1}
        box.commit{wait = 'submit'}
        box.begin()
        l:replace{1, 'ignored'}
        -- A transaction containing only NOPs bypasses limbo. Keep a real
        -- change so this local transaction waits behind the synchronous one,
        -- and recovery reaches the TXN_WAIT_SYNC branch of
        -- txn_on_journal_write().
        l:replace{2}
        box.commit{wait = 'submit'}
        box.ctl.wal_sync()
        t.assert_equals(box.info.synchro.queue.len, 2)
        -- The global LSN must exceed the local LSN. If recovery misclassifies
        -- the NOP as global, its local LSN makes the global ACK move backwards.
        t.assert_gt(box.info.lsn, box.info.vclock[0])
    end)
    cg.server:restart({box_cfg = {
        replication_synchro_quorum = 2,
    }})
    cg.server:exec(function()
        -- The local NOP must not acknowledge the global synchronous LSN.
        t.assert_equals(box.info.synchro.queue.len, 2)
        t.assert_equals(box.space.sync:select{}, {{1}})
        t.assert_equals(box.space.loc:select{}, {{1}, {2}})
    end)
end
