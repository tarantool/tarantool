local server = require('luatest.server')
local t = require('luatest')

local g = t.group('vector_replication')

g.before_each(function(cg)
    cg.master = server:new({alias = 'vector_master'})
    cg.replica = server:new({
        alias = 'vector_replica',
        box_cfg = {
            read_only = true,
            replication = cg.master.net_box_uri,
        },
    })
    cg.master:start()
end)

g.after_each(function(cg)
    cg.replica:drop()
    cg.master:drop()
end)

g.test_snapshot_join_and_async_apply = function(cg)
    cg.master:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.schema.space.create('vector_repl')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
        box.snapshot()
    end)
    cg.replica:start()
    cg.replica:wait_for_vclock_of(cg.master)
    cg.replica:exec(function()
        local s = box.space.vector_repl
        local vector = require('experimental.embedding').new({1, 0})
        local rows, _, distances = s.index.vec:vector_search(vector, {
            limit = 2, with_distance = true,
        })
        t.assert_equals({#rows, rows[1][1], rows[2][1], distances[1]},
                        {2, 1, 2, 0})
    end)
    cg.master:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_repl
        s:replace{2, embedding.new({0.9, 0.1})}
        s:delete{1}
        s:insert{3, embedding.new({1, 0})}
    end)
    cg.replica:wait_for_vclock_of(cg.master)
    cg.replica:exec(function()
        local s = box.space.vector_repl
        local vector = require('experimental.embedding').new({1, 0})
        local rows, _, distances = s.index.vec:vector_search(vector, {
            limit = 3, with_distance = true,
        })
        t.assert_equals(#rows, 2)
        t.assert_equals({rows[1][1], distances[1]}, {3, 0})
        t.assert_equals(rows[2][1], 2)
    end)
end
