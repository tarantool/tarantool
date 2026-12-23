local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new()
    cg.server:start()
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        s:create_index('pk')
        box.atomic(function()
            for i = 1, 30 do s:replace{i} end
        end)
    end)
end)

g.after_each(function(cg)
    cg.server:drop()
end)

-- gh-10930: tuples copied from writers prepared before the build must not
-- survive their WAL rollback in the new secondary index.
-- The dependent batch must fail together with its source transaction.
g.test_rollback_of_writer_prepared_before_build = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local expected = s:select{}
        local errinj = box.error.injection
        errinj.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
        local writer = fiber.create(function()
            box.begin()
            for i = 1, 10 do s:replace{i, 'rolled back'} end
            t.assert_error_covers({code = box.error.WAL_IO}, box.commit)
            errinj.set('ERRINJ_WAL_WRITE', false)
        end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(errinj.get('ERRINJ_WAL_DELAY'))
        end)

        -- Start the scan while the replacements are still prepared.
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.create(function()
            t.assert_error_covers({code = box.error.CASCADE_ROLLBACK},
                                  s.create_index, s, 'sk')
        end)
        builder:set_joinable(true)
        errinj.set('ERRINJ_WAL_WRITE', true)
        errinj.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.assert(builder:join())

        t.assert_equals(s:select{}, expected)
        t.assert_equals(s.index.sk, nil)
    end)
end

-- gh-10931: the scan must undo copies of concurrent replacements that were
-- ahead of its cursor when captured and whose WAL write later fails.
g.test_rollback_of_writer_started_during_build = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local expected = s:select{}
        local errinj = box.error.injection
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.create(function()
            t.assert_error_covers({code = box.error.CASCADE_ROLLBACK},
                                  s.create_index, s, 'sk')
        end)
        builder:set_joinable(true)
        -- Finish the first batch before delaying the concurrent writer.
        box.ctl.wal_sync()
        t.assert_equals(box.space._index_local:get{s.id, 1}[3], {10})

        errinj.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
        local writer = fiber.create(function()
            box.begin()
            -- These rows are ahead of the first batch's cursor.
            for i = 11, 20 do s:replace{i, 'rolled back'} end
            t.assert_error_covers({code = box.error.WAL_IO}, box.commit)
            errinj.set('ERRINJ_WAL_WRITE', false)
        end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(errinj.get('ERRINJ_WAL_DELAY'))
        end)

        -- The prepared cursor proves that the next batch has copied
        -- the replacements while their source is still waiting for WAL.
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            local marker = box.space._index_local:get{s.id, 1}
            t.assert(marker)
            t.assert_ge(marker[3][1], 20)
        end)
        errinj.set('ERRINJ_WAL_WRITE', true)
        errinj.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        t.assert(builder:join())

        t.assert_equals(s:select{}, expected)
        t.assert_equals(s.index.sk, nil)
    end)
end
