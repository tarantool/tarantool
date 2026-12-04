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
        box.cfg{replication_synchro_quorum = 1,
                replication_synchro_timeout = 0.05}
        box.space.vector_sync:drop()
    end)
end)

g.test_timeout_rollback_preserves_vector_index = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_sync
        box.cfg{replication_synchro_quorum = 2}
        t.assert_error_covers({code = box.error.SYNC_QUORUM_TIMEOUT},
                              s.replace, s, {1, embedding.new({0, 1})})
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        local rows, _, distances = s.index.vec:search({1, 0}, {
            limit = 1, with_distance = true,
        })
        t.assert_equals({rows[1][2], distances[1]},
                        {embedding.new({1, 0}), 0})
    end)
end

g.test_linearizable_replace = function(cg)
    t.skip_if(not cg.params.mvcc, 'linearizable transactions require MVCC')
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_sync
        local vec = s.index.vec
        local opts = {iterator = 'neighbor', limit = 2}
        local old, new = {1, e({1, 0})}, {1, e({0, 1})}
        for _, commit in ipairs({false, true}) do
            box.begin({txn_isolation = 'linearizable'})
            s:replace(new)
            t.assert_equals(vec:select({{0, 1}}, opts), {new})
            t.assert_equals(vec:search({0, 1}, {limit = 2}), {new})
            t.assert_equals(vec:count(), s.index.pk:count())
            t.assert_equals(vec:len(), s.index.pk:len())
            if commit then
                box.commit()
            else
                box.rollback()
            end
            t.assert_equals(vec:select({{0, 1}}, opts), {commit and new or old})
        end
    end)
end

g.test_linearizable_read_unconfirmed = function(cg)
    t.skip_if(not cg.params.mvcc, 'linearizable transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local e = require('experimental.embedding').new
        local s = box.space.vector_sync
        local vec = s.index.vec
        local old, new = {1, e({1, 0})}, {2, e({0, 1})}
        box.cfg{replication_synchro_quorum = 2,
                replication_synchro_timeout = 1000}
        box.begin({txn_isolation = 'linearizable'})
        local writer = fiber.create(s.insert, s, new)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 1)
        end)
        local opts = {iterator = 'neighbor', limit = 2}
        t.assert_equals(vec:select({{0, 1}}, opts), {old})
        t.assert_equals(vec:count(), 1)
        t.assert_equals(vec:len(), 1)
        box.cfg{replication_synchro_quorum = 1}
        t.assert(writer:join())
        t.assert_equals(vec:select({{0, 1}}, opts), {old})
        box.commit()
        box.begin({txn_isolation = 'linearizable'})
        t.assert_equals(vec:select({{0, 1}}, opts), {new, old})
        box.commit()
    end)
end
