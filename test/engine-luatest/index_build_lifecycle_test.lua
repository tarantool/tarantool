local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_lifecycle', t.helpers.matrix{
    engine = {'memtx', 'vinyl'},
    interruption = {'cancel', 'timeout'},
    completion = {'commit', 'rollback'},
})

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_detached_batch = function(cg)
    t.skip_if(cg.params.interruption == 'timeout' and
              cg.params.completion == 'rollback',
              'Rollback after detachment requires another limbo owner')
    cg.server:exec(function(params)
        local fiber = require('fiber')
        local compat = require('compat')
        compat.replication_synchro_timeout = 'new'
        box.cfg{txn_synchro_timeout = 1000}
        box.ctl.promote()
        local s = box.schema.space.create('test', {engine = params.engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        s:alter{is_sync = true}
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(box.space._index_local:get{s.id, 1})
        end)
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        box.cfg{replication_synchro_quorum = 2}
        local writer = fiber.new(function() s:replace{key, 1000 + key} end)
        writer:set_joinable(true)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            box.begin{txn_isolation = 'read-committed'}
            local marker = box.space._index_local:get{s.id, 1}
            box.commit()
            t.assert(marker and marker[3][1] >= key)
            t.assert_ge(box.info.synchro.queue.len, 2)
        end)
        if params.interruption == 'cancel' then
            builder:cancel()
        else
            box.cfg{txn_synchro_timeout = 0.01}
        end
        -- Neither cancellation nor timeout may destroy a batch that still
        -- owns prepared index entries. It must survive either limbo outcome.
        fiber.sleep(0.05)
        t.assert_not_equals(builder:status(), 'dead')
        if params.completion == 'commit' then
            box.cfg{replication_synchro_quorum = 1}
        else
            compat.replication_synchro_timeout = 'old'
            box.cfg{replication_synchro_timeout = 0.01}
            -- The original source writer is still waiting. Its timeout
            -- rolls back both the source and the detached batch.
        end
        writer:join()
        local ok, err = builder:join()
        t.assert_not(ok)
        if params.interruption == 'cancel' then
            t.assert_equals(err.type, 'FiberIsCancelled')
        else
            t.assert_equals(err.code, box.error.SYNC_TIMEOUT)
        end
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.info.synchro.queue.len, 0)
        box.cfg{replication_synchro_quorum = 1}
        -- Reusing the index ID must not inherit callbacks or reservations.
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
        t.assert_equals(box.space._index_local:select{}, {})
    end, {cg.params})
end
