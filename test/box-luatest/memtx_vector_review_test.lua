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
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        end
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

g.test_reuse_with_delayed_maintenance = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local inject = box.error.injection.set
        local s = box.space.vector_review
        local idx = s.index.vec
        for i = 1, 128 do s:insert{i, e({i, 0}), 'old'} end
        inject('ERRINJ_VECTOR_REBUILD_DELAY', true)
        for i = 1, 64 do s:delete{i} end
        box.internal.memtx_tx_gc(1000)
        t.helpers.retrying({}, function()
            t.assert(idx:stat().maintenance.running)
        end)
        local nodes = idx:stat().slots.nodes
        for i = 1, 16 do
            s:insert{i, e({i, 0}), 'reused'}
        end
        t.assert_equals(idx:stat().slots.nodes, nodes)
        inject('ERRINJ_VECTOR_REBUILD_DELAY', false)
        t.helpers.retrying({}, function()
            t.assert_equals(idx:stat().maintenance.rebuilds, 1)
        end)
        t.assert_equals(idx:search({1, 0}, {limit = 1}), {s:get{1}})
    end)
end
