local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_recovery', t.helpers.matrix{
    engine = {'memtx', 'vinyl'}, checkpoint = {false, true},
})

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_incomplete_build = function(cg)
    cg.server:exec(function(params)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = params.engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        fiber.create(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        t.helpers.retrying({}, function()
            local marker = box.atomic({txn_isolation = 'read-confirmed'},
                function() return box.space._index_local:get{s.id, 1} end)
            t.assert(marker)
        end)
        if params.checkpoint then box.snapshot() end
    end, {cg.params})
    cg.server.process:kill('KILL')
    cg.server:restart({box_cfg = {read_only = true}})
    cg.server:exec(function(engine)
        local s = box.space.test
        local id = s.id
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:select{}, {})
        box.cfg{read_only = false}
        s:drop()
        s = box.schema.space.create('test', {id = id, engine = engine})
        s:create_index('pk')
        s:insert{1, 10}
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, {{1, 10}})
        t.assert_equals(box.space._index_local:select{}, {})
    end, {cg.params.engine})
end

g.test_prepared_batch = function(cg)
    t.skip_if(cg.params.checkpoint, 'Prepared batch is recovered from WAL')
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        box.ctl.promote()
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        s:alter{is_sync = true}
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        fiber.create(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        t.helpers.retrying({}, function()
            t.assert(box.space._index_local:get{s.id, 1})
        end)
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        local local_lsn = box.info.vclock[0]
        box.cfg{replication_synchro_quorum = 2,
                replication_synchro_timeout = 1000}
        fiber.create(function() s:replace{key, 1000 + key} end)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            t.assert_ge(box.info.synchro.queue.len, 2)
            t.assert_gt(box.info.vclock[0], local_lsn)
        end)
    end, {cg.params.engine})
    cg.server.process:kill('KILL')
    cg.server:restart({box_cfg = {replication_synchro_quorum = 2,
                                replication_synchro_timeout = 1000}})
    cg.server:exec(function()
        local s = box.space.test
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:select{}, {})
        box.cfg{replication_synchro_quorum = 1}
        box.ctl.promote()
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        t.assert_equals(box.space._index_local:select{}, {})
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
    end)
end
