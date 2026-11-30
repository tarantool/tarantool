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
                               distance = 'l2', unique = false,
                               opts = {ef_search = 32},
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

g.test_failed_truncate_preserves_index = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        s:insert{1, embedding.new({1, 0})}
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
        local ok = pcall(function() s:truncate() end)
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_equals(ok, false)
        t.assert_equals(s:get{1}[2], embedding.new({1, 0}))
        t.assert_equals(s.index.vec:select({{1, 0}}, {
            iterator = 'neighbor', limit = 1,
        })[1][1], 1)
    end)
end
