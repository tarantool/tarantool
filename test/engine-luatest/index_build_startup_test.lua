local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_startup', t.helpers.matrix{
    engine = {'memtx', 'vinyl'}, force_recovery = {false, true},
})

g.before_each(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_recover_index_ddl = function(cg)
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        box.snapshot()
        -- Recovery must replay the index DDL over the populated space.
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
    end, {cg.params.engine})
    -- Force recovery sets MEMTX_OK early, but must not enable batch
    -- transactions while the instance is still being initialized.
    cg.server:restart({box_cfg = {force_recovery = cg.params.force_recovery}})
    cg.server:exec(function()
        local s = box.space.test
        t.assert_equals(s:count(), 30)
        t.assert_equals(s.index.sk:select{}, s:select{})
        t.assert_equals(box.space._index_local:select{}, {})
    end)
end
