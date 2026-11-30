local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_review')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'payload', type = 'string'},
                  {name = 'bucket', type = 'unsigned', is_nullable = true}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                              distance = 'l2', unique = false,
                              parts = {{2, 'embedding'}}})
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.rollback()
        if box.space.vector_review then box.space.vector_review:drop() end
    end)
end)

g.test_search_own_changes = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_review
        for i = 1, 40 do s:insert{i, embedding.new({i, 0}), 'old'} end
        box.begin()
        local query = {limit = 1, filter = {field = 'bucket', values = {1}}}
        s:replace{1, embedding.new({100, 0}), 'new', 1}
        t.assert_equals(s.index.vec:search({0, 0}, query), {s:get{1}})
        local rows = s.index.vec:search({0, 0}, {limit = 40})
        t.assert_equals(rows[1][1], 2)
        t.assert_equals(rows[#rows][1], 1)
        box.rollback()
        t.assert_equals(s.index.vec:search({0, 0}, query), {})
        t.assert_equals(s.index.vec:search({0, 0}, {limit = 1})[1][1], 1)
    end)
end
