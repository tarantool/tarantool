local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({
        box_cfg = {
            vinyl_cache = 0,
        }
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        box.error.injection.set('ERRINJ_VY_READ_PAGE_DELAY', false)
        box.error.injection.set('ERRINJ_VY_DUMP_DELAY', false)
        if box.space.test ~= nil then
            box.space.test:drop()
        end
    end)
end)

g.test_restore_sealed_mem_iterators_after_rollback = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        s:insert{1, 10}
        s:insert{2, 20}
        box.snapshot()
        -- Keep the sealed mem nonempty after the pending source rolls back.
        s:insert{3, 30}
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local source = fiber.create(function() s:replace{1, 100} end)
        source:set_joinable(true)
        box.error.injection.set('ERRINJ_VY_DUMP_DELAY', true)
        local snapshot = fiber.create(box.snapshot)
        snapshot:set_joinable(true)
        -- Wait for the scheduler to move the active mem to the sealed list.
        fiber.sleep(0.1)
        box.error.injection.set('ERRINJ_VY_READ_PAGE_DELAY', true)
        local result
        local reader = fiber.create(function()
            box.begin{txn_isolation = 'read-committed'}
            -- Add a write to make the correctness violation clear. With a
            -- read-only reader, this could be dismissed as allowed
            -- read-committed behavior: we do not guarantee that versions read
            -- by such a transaction will commit. A read-write transaction must
            -- not commit if a version it read rolls back.
            s:insert{4, 40}
            result = s:pairs():head()
            box.commit()
        end)
        reader:set_joinable(true)
        -- The reader got stuck while reading from disk.
        t.assert_not_equals(reader:status(), 'dead')
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local ok, err = source:join()
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.WAL_IO)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        box.error.injection.set('ERRINJ_VY_READ_PAGE_DELAY', false)
        local ok, _ = reader:join()
        t.assert(ok)
        t.assert_equals(result, {1, 10})
        box.error.injection.set('ERRINJ_VY_DUMP_DELAY', false)
        snapshot:join()
    end)
end
