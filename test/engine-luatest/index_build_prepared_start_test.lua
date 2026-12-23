local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_prepared_start', t.helpers.matrix{
    engine = {'memtx', 'vinyl'}, mvcc = {false, true},
    pending = {'wal', 'limbo'}, rollback = {false, true},
})

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
    cg.server:start()
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
    end, {cg.params.engine})
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_source_prepared_before_build = function(cg)
    cg.server:exec(function(params)
        local fiber = require('fiber')
        local s = box.space.test
        if params.pending == 'limbo' then
            box.ctl.promote()
            s:alter{is_sync = true}
            require('compat').replication_synchro_timeout = 'old'
            box.cfg{replication_synchro_quorum = 2,
                    replication_synchro_timeout = 1000}
        else
            box.error.injection.set('ERRINJ_WAL_DELAY', true)
        end
        local source_lsn = box.info.lsn + 1
        -- This statement predates the builder's on_replace trigger.
        local writer = fiber.new(function() s:replace{1, 1000} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local tuple = s:get{1}
            box.commit()
            t.assert_equals(tuple, {1, 1000})
            if params.pending == 'limbo' then
                t.assert_ge(box.info.lsn, source_lsn)
                t.assert_equals(box.info.synchro.queue.len, 1)
            end
        end)
        t.assert_not_equals(writer:status(), 'dead')

        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        -- Reading a prepared marker proves that a batch copied the source
        -- without waiting for its WAL write or quorum confirmation.
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local marker = box.space._index_local:get{s.id, 1}
            box.commit()
            t.assert(marker)
            t.assert_ge(marker[3][1], 1)
            if params.pending == 'limbo' then
                t.assert_equals(box.info.synchro.queue.len, 2)
            end
        end)
        t.assert_not_equals(writer:status(), 'dead')
        t.assert_not_equals(builder:status(), 'dead')

        if params.pending == 'limbo' then
            if params.rollback then
                box.cfg{replication_synchro_timeout = 0.001}
            else
                box.cfg{replication_synchro_quorum = 1}
            end
        else
            box.error.injection.set('ERRINJ_WAL_WRITE', params.rollback)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
        end
        local writer_ok, writer_err = writer:join(10)
        local builder_ok, builder_err = builder:join(10)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        box.cfg{replication_synchro_quorum = 1, replication_synchro_timeout = 5}

        if params.rollback then
            t.assert_not(writer_ok, tostring(writer_err))
            t.assert_not(builder_ok, tostring(builder_err))
            t.assert_equals(s:get{1}, {1, 10})
            t.assert_equals(s.index.sk, nil)
            t.assert_equals(box.space._index_local:select{}, {})
            -- A new attempt must not inherit rows or progress from the
            -- batch that depended on the rolled-back source transaction.
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        else
            t.assert(writer_ok, tostring(writer_err))
            t.assert(builder_ok, tostring(builder_err))
            t.assert_equals(s:get{1}, {1, 1000})
        end
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
        t.assert_equals(box.space._index_local:select{}, {})
    end, {cg.params})
end
