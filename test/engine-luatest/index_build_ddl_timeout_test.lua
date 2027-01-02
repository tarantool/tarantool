local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_ddl_timeout', t.helpers.matrix{
    engine = {'memtx', 'vinyl'},
})

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        box.rollback()
    end)
    cg.server:drop()
end)

g.test_timed_out_ddl_is_not_published = function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        local rows = s:select{}
        local ready = fiber.channel(1)
        local proceed = fiber.channel(1)
        local timeout = 0.1

        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            box.begin{timeout = timeout}
            local ok, err = pcall(function()
                ready:put(true)
                -- The first yield arms the timer before index building
                -- temporarily detaches the transaction from its fiber.
                t.assert(proceed:get(10))
                t.assert_error_covers({code = box.error.TRANSACTION_TIMEOUT},
                    function()
                        s:create_index('sk', {parts = {{2, 'unsigned'}}})
                    end)
                t.assert_equals(s.index.sk, nil)
                fiber.sleep(0)
                t.assert_equals(s.index.sk, nil)
            end)
            box.rollback()
            return ok, err
        end)
        builder:set_joinable(true)
        t.assert(ready:get(10))
        t.assert(proceed:put(true, 10))
        t.helpers.retrying({timeout = 10}, function()
            t.assert(box.space._index_local:get{s.id, 1})
        end)
        fiber.sleep(timeout * 2)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)

        local joined, ok, err = builder:join(10)
        t.assert(joined, tostring(ok))
        if not ok then error(err) end
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(s:select{}, rows)
        t.assert_equals(box.space._index:get{s.id, 1}, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, rows)
    end, {cg.params.engine})
end
