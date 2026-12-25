local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

-- gh-10170: a committed write to an already scanned key must not abort an
-- index build with MVCC enabled. The new index must contain the updated tuple.
g.test_write_to_scanned_key = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end

        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local index_built = false
        -- The Memtx builder reads key 1 before its first yield. Keep it
        -- paused after that prefix while the other transaction commits.
        local builder = fiber.create(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
            index_built = true
        end)
        builder:set_joinable(true)
        t.assert_equals(s:replace{1, 1000}, {1, 1000})
        t.assert_not(index_built)

        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert(ok, tostring(err))
        t.assert(index_built)
        t.assert_equals(s.index.sk:get{10}, nil)
        t.assert_equals(s.index.sk:get{1000}, {1, 1000})
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
    end)
end
