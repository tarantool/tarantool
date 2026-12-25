local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl_large_tuple')

g.after_each(function(cg)
    if cg.server ~= nil then
        cg.server:drop()
    end
end)

g.test_tuple_exceeds_quota = function(cg)
    cg.server = server:new({box_cfg = {
        vinyl_memory = 8 * 1024 * 1024,
        vinyl_max_tuple_size = 4 * 1024 * 1024,
        vinyl_cache = 0,
    }})
    cg.server:start()
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local payload = string.rep('x', 2 * 1024 * 1024)
        for i = 1, 2 do
            s:insert{i, i, payload}
        end
        box.snapshot()
    end)

    -- Existing disk tuples may exceed the memory limit of a later run.
    cg.server:restart({box_cfg = {
        vinyl_memory = 1024 * 1024,
        vinyl_max_tuple_size = 4 * 1024 * 1024,
        vinyl_cache = 0,
    }})
    cg.server:exec(function()
        local s = box.space.test
        t.assert_gt(s:get{1}:bsize(), box.cfg.vinyl_memory)
        -- Each row needs its own batch. The next batch must allow the
        -- previous insertion to be dumped before reserving another copy.
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, s:select{})
        t.assert_equals(s.index.sk:count(), 2)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        box.snapshot()
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
    end)
end
