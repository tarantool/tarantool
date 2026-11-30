local server = require('luatest.server')
local t = require('luatest')

local g = t.group('memtx_vector_sync', {{mvcc = false}, {mvcc = true}})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {
        memtx_use_mvcc_engine = cg.params.mvcc,
        replication_synchro_quorum = 1,
        replication_synchro_timeout = 0.05,
    }})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.schema.space.create('vector_sync', {is_sync = true})
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
        box.ctl.promote()
        s:insert{1, embedding.new({1, 0})}
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.space.vector_sync:drop()
    end)
end)

g.test_linearizable_replace = function(cg)
    t.skip_if(not cg.params.mvcc, 'linearizable transactions require MVCC')
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_sync
        local vec = s.index.vec
        local old, new = {1, e({1, 0})}, {1, e({0, 1})}
        for _, commit in ipairs({false, true}) do
            box.begin({txn_isolation = 'linearizable'})
            s:replace(new)
            t.assert_equals(s:get{1}, new)
            t.assert_equals(vec:count(), s.index.pk:count())
            t.assert_equals(vec:len(), s.index.pk:len())
            if commit then
                box.commit()
            else
                box.rollback()
            end
            t.assert_equals(s:get{1}, commit and new or old)
        end
    end)
end
