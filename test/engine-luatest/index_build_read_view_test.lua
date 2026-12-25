local t = require('luatest')
local server = require('luatest.server')
local g = t.group(nil, t.helpers.matrix{engine = {'memtx', 'vinyl'}})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_other_space_snapshot = function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local a = box.schema.space.create('a', {engine = engine})
        local b = box.schema.space.create('b', {engine = engine})
        a:create_index('pk')
        b:create_index('pk')
        a:insert{1, 'old'}
        b:insert{1, 'old'}
        box.begin()
        t.assert_equals(a:get{1}, {1, 'old'})
        local f = fiber.new(function()
            box.begin()
            a:replace{1, 'new'}
            b:replace{1, 'new'}
            box.commit()
            b:create_index('sk', {parts = {{2, 'string'}}})
        end)
        f:set_joinable(true)
        t.assert(f:join())
        t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                              b.index.sk.get, b.index.sk, 'new')
        t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                              box.commit)
        a:drop()
        b:drop()
    end, {cg.params.engine})
end

g.test_enter_old_view_after_publication = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local a = box.schema.space.create('a', {engine = engine})
        local b = box.schema.space.create('b', {engine = engine})
        a:create_index('pk')
        b:create_index('pk')
        a:insert{1, 'old'}
        b:insert{1, 'old'}
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() a:replace{1, 'new'} end)
        writer:set_joinable(true)
        local ddl = fiber.new(function()
            b:format{{name = 'id', type = 'unsigned'},
                     {name = 'value', type = 'string'}}
        end)
        ddl:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert_equals(b:format()[2].name, 'value')
        end)
        box.begin({txn_isolation = 'read-confirmed'})
        local ok, err = pcall(function()
            a:get{1}
            -- Memtx may discover the conflict while clarifying the tuple.
            -- The next request must reject the aborted transaction.
            b:get{1}
            box.commit()
        end)
        box.rollback()
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        t.assert(ddl:join())
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
        a:drop()
        b:drop()
    end, {cg.params.engine})
end
