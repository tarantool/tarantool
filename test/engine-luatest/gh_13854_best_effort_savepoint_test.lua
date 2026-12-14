local server = require('luatest.server')
local t = require('luatest')

local g = t.group(nil, {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_each(function(cg)
    cg.server = server:new{
        box_cfg = {memtx_use_mvcc_engine = true},
    }
    cg.server:start()
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        s:insert{1, 'old'}
    end, {cg.params.engine})
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_rollback_to_savepoint = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local writer = fiber.create(function()
            fiber.self():set_joinable(true)
            s:replace{1, 'new'}
        end)

        -- Do not yield until both reads finish: the writer must stay prepared.
        box.begin{txn_isolation = 'best-effort'}
        local svp = box.savepoint()
        s:insert{2, 'scratch'}
        t.assert_equals(s:get(1), {1, 'new'})
        box.rollback_to_savepoint(svp)
        t.assert_equals(s:get(1), {1, 'new'})
        t.assert_equals(s:get(2), nil)
        box.commit()

        -- Reusing the transaction object must reset its read-write state.
        box.begin{txn_isolation = 'best-effort'}
        t.assert_equals(s:get(1), {1, 'old'})
        box.commit()

        t.assert(writer:join())
        t.assert_equals(s:select(), {{1, 'new'}})
    end)
end

g.test_statement_rollback = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local writer = fiber.create(function()
            fiber.self():set_joinable(true)
            s:replace{1, 'new'}
        end)

        local before
        s:on_replace(function()
            before = s:get(1)
            error('statement failed', 0)
        end)

        -- A failed first write must not hide prepared tuples read by a trigger.
        box.begin{txn_isolation = 'best-effort'}
        t.assert_error_msg_content_equals('statement failed', function()
            s:insert{2, 'scratch'}
        end)
        t.assert_equals(before, {1, 'new'})
        t.assert_equals(s:get(1), {1, 'new'})
        t.assert_equals(s:get(2), nil)
        box.commit()

        t.assert(writer:join())
        t.assert_equals(s:select(), {{1, 'new'}})
    end)
end
