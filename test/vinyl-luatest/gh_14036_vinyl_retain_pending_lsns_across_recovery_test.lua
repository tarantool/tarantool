local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({
        env = {TARANTOOL_RUN_BEFORE_BOX_CFG = [[
            require('compat').replication_synchro_timeout = 'new'
        ]]},
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_confirm_pending_with_later_wal_rows = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        box.ctl.promote()
        local s = box.schema.space.create('test', {
            engine = 'vinyl', is_sync = true,
        })
        s:create_index('pk')
        local other = box.schema.space.create('other')
        other:create_index('pk')
        s:insert{1, 'confirmed'}
        box.snapshot()
        box.cfg{replication_synchro_quorum = 2}
        local lsn = box.info.lsn
        fiber.create(function() s:replace{1, 'pending'} end)
        t.helpers.retrying({}, function()
            t.assert_ge(box.info.synchro.queue.len, 1)
            t.assert_gt(box.info.lsn, lsn)
        end)
        lsn = box.info.lsn
        fiber.create(function() other:insert{1} end)
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 2)
            t.assert_gt(box.info.lsn, lsn)
        end)
    end)
    cg.server:restart({box_cfg = {replication_synchro_quorum = 2}})
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local ready = fiber.channel(1)
        local proceed = fiber.channel(1)
        local reader = fiber.new(function()
            -- Skipping the prepared version creates a read view. Its LSN
            -- must include dumped tuples and exclude the pending version,
            -- even after that version receives its original WAL signature.
            box.begin{txn_isolation = 'read-confirmed'}
            t.assert_equals(s:get{1}, {1, 'confirmed'})
            ready:put(true)
            t.assert(proceed:get(10))
            t.assert_equals(s:get{1}, {1, 'confirmed'})
            box.commit()
        end)
        reader:set_joinable(true)
        t.assert(ready:get(10))
        box.cfg{replication_synchro_quorum = 1}
        box.ctl.promote()
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        proceed:put(true)
        local ok, err = reader:join(10)
        t.assert(ok, tostring(err))
        t.assert_equals(s:get{1}, {1, 'pending'})
        t.assert_equals(box.space.other:get{1}, {1})
    end)
end
