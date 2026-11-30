local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_lifecycle')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'euclid', unique = false,
                               ef_search = 32,
                               parts = {{2, 'embedding'}}})
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if box.space.vector_lifecycle ~= nil then
            box.space.vector_lifecycle:drop()
        end
    end)
end)

g.test_snapshot_then_wal_updates = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
        box.snapshot()
        s:replace{2, embedding.new({0.9, 0.1})}
        s:delete{1}
        s:insert{3, embedding.new({1, 0})}
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.vector_lifecycle
        local e = require('experimental.embedding').new
        local rows, _, distances = s.index.vec:vector_search(e({1, 0}), {
            limit = 3, with_distance = true,
        })
        t.assert_equals(#rows, 2)
        t.assert_equals({rows[1][1], distances[1]}, {3, 0})
        t.assert_equals(rows[2][1], 2)
    end)
end

g.test_failed_truncate_preserves_index = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({1, 0})
        s:insert{1, vector}
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
        local ok = pcall(function() s:truncate() end)
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_equals(ok, false)
        t.assert_equals(s:get{1}[2], embedding.new({1, 0}))
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
    end)
end
