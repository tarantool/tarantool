local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl_duplicate_regression')

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new()
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

-- gh-12284: the scan must check a unique key against a concurrent prepared
-- insertion. Checking only committed owners can publish an index with
-- duplicates.
g.test_scan_conflicts_with_prepared_insertion = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        box.atomic(function()
            s:replace{1, 1}
            -- Fill the first batch so {5, 2} is still ahead of the cursor
            -- when the concurrent insertion of {3, 2} reaches the new index.
            s:replace{4, 4}
            s:replace{5, 2}
        end)

        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.create(function()
            t.assert_error_covers({code = box.error.TUPLE_FOUND},
                                  s.create_index, s, 'sk', {
                                      parts = {{2, 'unsigned'}}, unique = true,
                                  })
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            local marker = box.space._index_local:get{s.id, 1}
            t.assert(marker)
            t.assert_equals(marker[3], {4})
        end)
        -- Finish the first batch's WAL before delaying the concurrent write.
        box.ctl.wal_sync()

        errinj.set('ERRINJ_WAL_DELAY', true)
        local writer_done = false
        local writer = fiber.create(function()
            s:replace{3, 2}
            writer_done = true
        end)
        writer:set_joinable(true)
        local prepared = box.atomic({txn_isolation = 'read-committed'},
                                    function() return s:get{3} end)
        t.assert_equals(prepared, {3, 2})

        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        -- Removing the progress record means the duplicate was detected.
        -- Keep the writer prepared until then, otherwise a committed-owner
        -- lookup could hide the bug in the scan's uniqueness check.
        t.helpers.retrying({}, function()
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        end)
        t.assert_not(writer_done)
        errinj.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        t.assert(builder:join())

        t.assert_equals(s.index.sk, nil)
        t.assert_equals(s:select{}, {{1, 1}, {3, 2}, {4, 4}, {5, 2}})
    end)
end
