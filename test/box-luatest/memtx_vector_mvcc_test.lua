local server = require('luatest.server')
local t = require('luatest')

local g = t.group('memtx_vector_mvcc')

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_mvcc')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.space.vector_mvcc:drop()
    end)
end)

g.test_reader_keeps_vector_version = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        s:insert{1, e({1, 0})}
        box.begin()
        local before = s.index.vec:select({{1, 0}},
                                          {iterator = 'neighbor', limit = 1})
        t.assert_equals(before[1][2], e({1, 0}))
        fiber.create(function()
            complete:put(pcall(function()
                s:replace{1, e({0, 1})}
                local current = s.index.vec:select({{1, 0}},
                                                   {iterator = 'neighbor',
                                                    limit = 2})
                t.assert_equals(#current, 1)
                t.assert_equals(current[1][2], e({0, 1}))
            end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:select({{1, 0}},
                                         {iterator = 'neighbor', limit = 1})
        box.rollback()
        t.assert_equals(after[1][2], e({1, 0}))
    end)
end

g.test_reader_keeps_deleted_version = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        s:insert{1, e({1, 0})}
        box.begin()
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        1)
        fiber.create(function()
            complete:put(pcall(function()
                s:delete{1}
                local current = s.index.vec:select({{1, 0}},
                                                    {iterator = 'neighbor',
                                                     limit = 1})
                t.assert_equals(current, {})
            end))
        end)
        t.assert_equals(complete:get(), true)
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        1)
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1}), {})
    end)
end

g.test_bucket_and_primary_key_versions = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'bucket_id', type = 'unsigned'}})
        s:insert{1, e({1, 0}), 1}
        box.begin()
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][3],
                        1)
        fiber.create(function()
            complete:put(pcall(function()
                s:replace{1, e({1, 0}), 2}
                s:delete{1}
                s:insert{2, e({1, 0}), 3}
                local current = s.index.vec:select({{1, 0}},
                                                   {iterator = 'neighbor',
                                                    limit = 2})
                t.assert_equals(#current, 1)
                t.assert_equals(current[1]:totable(), {2, e({1, 0}), 3})
            end))
        end)
        t.assert_equals(complete:get(), true)
        local old = s.index.vec:select({{1, 0}},
                                       {iterator = 'neighbor', limit = 2})
        t.assert_equals(#old, 1)
        t.assert_equals(old[1]:totable(), {1, e({1, 0}), 1})
        box.rollback()
    end)
end

g.test_read_your_writes = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        box.begin()
        s:insert{1, e({1, 0})}
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        1)
        s:replace{1, e({0, 1})}
        local current = s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor', limit = 2})
        t.assert_equals(#current, 1)
        t.assert_equals(current[1][2], e({0, 1}))
        s:delete{1}
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1}), {})
        box.rollback()
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1}), {})
    end)
end

g.test_uncommitted_insert_is_invisible = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local staged = fiber.channel(1)
        local release = fiber.channel(1)
        local complete = fiber.channel(1)
        local isolations = {'best-effort', 'read-committed',
                            'read-confirmed'}
        for id, isolation in ipairs(isolations) do
            fiber.create(function()
                complete:put(pcall(function()
                    box.begin()
                    s:insert{id, e({1, 0})}
                    staged:put(true)
                    release:get()
                    box.commit()
                end))
            end)
            staged:get()
            box.begin({txn_isolation = isolation})
            local visible = s.index.vec:select({{1, 0}},
                                                {iterator = 'neighbor',
                                                 limit = 3})
            t.assert_equals(#visible, id - 1, isolation)
            for _, tuple in ipairs(visible) do
                t.assert_not_equals(tuple[1], id, isolation)
            end
            release:put(true)
            t.assert_equals(complete:get(), true)
            box.rollback()
            t.assert_equals(s:get{id}[1], id)
        end
    end)
end

g.test_empty_search_tracks_space = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        box.begin()
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1}), {})
        fiber.create(function()
            complete:put(pcall(function() s:insert{1, e({1, 0})} end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:select({{1, 0}},
                                         {iterator = 'neighbor', limit = 1})
        box.rollback()
        t.assert_equals(after, {})
    end)
end

g.test_empty_search_and_space_invalidation = function(cg)
    cg.server:exec(function()
        local reader = require('test.box.lua.txn_proxy').new()
        local s = box.space.vector_mvcc
        local other = box.schema.space.create('other')
        other:create_index('pk')
        s:create_index('vec2', {type = 'experimental.vector'})
        -- No tuple was read, so only the space tracks the reader.
        reader:begin()
        local read = 'box.space.vector_mvcc.index.%s:select({{1, 0}}, ' ..
                     '{iterator = "neighbor", limit = 1})'
        t.assert_equals(reader(read:format('vec')), {{}})
        t.assert_equals(reader(read:format('vec2')), {{}})
        other:insert{1}
        t.assert_equals(reader('box.space.other:get{1}[1]'), {1})
        s.index.vec2:drop()
        t.assert_equals(reader:commit(),
                        {{error = 'Transaction has been aborted by conflict'}})
        reader:close()
        other:drop()
    end)
end

g.test_distant_update_conflicts_with_index_read = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        s:insert{1, e({0.8, 0.2})}
        s:insert{2, e({-1, 0})}
        box.begin()
        local before = s.index.vec:select({{1, 0}},
                                          {iterator = 'neighbor', limit = 1})
        t.assert_equals(before[1][1], 1)
        fiber.create(function()
            complete:put(pcall(function() s:replace{2, e({1, 0})} end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:select({{1, 0}},
                                         {iterator = 'neighbor', limit = 1})
        box.rollback()
        t.assert_equals(after[1][1], 1)
    end)
end

g.test_two_empty_readers_cannot_both_insert = function(cg)
    cg.server:exec(function()
        local proxy = require('test.box.lua.txn_proxy')
        local a = proxy.new()
        local b = proxy.new()
        a:begin()
        b:begin()
        t.assert_equals(a('box.space.vector_mvcc.index.vec:' ..
                          'select({{1, 0}}, {iterator="neighbor", limit=1})'),
                        {{}})
        t.assert_equals(b('box.space.vector_mvcc.index.vec:' ..
                          'select({{1, 0}}, {iterator="neighbor", limit=1})'),
                        {{}})
        local insert = 'box.space.vector_mvcc:insert{%d, ' ..
                       'require("experimental.embedding").new({1, 0})}[1]'
        t.assert_equals(a(insert:format(1)), {1})
        t.assert_equals(b(insert:format(2)), {2})
        t.assert_equals(a:commit(), '')
        t.assert_equals(b:commit(),
                        {{error = 'Transaction has been aborted by conflict'}})
        t.assert_equals(box.space.vector_mvcc:get{1}[1], 1)
        t.assert_equals(box.space.vector_mvcc:get{2}, nil)
    end)
end

g.test_disjoint_updates_conflict_after_index_read = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local proxy = require('test.box.lua.txn_proxy')
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        s:insert{2, e({0, 1})}
        local a = proxy.new()
        local b = proxy.new()
        a:begin()
        b:begin()
        t.assert_equals(a('box.space.vector_mvcc.index.vec:' ..
                          'select({{1, 0}}, {iterator="neighbor", limit=1})')
                        [1][1][1], 1)
        t.assert_equals(b('box.space.vector_mvcc.index.vec:' ..
                          'select({{0, 1}}, {iterator="neighbor", limit=1})')
                        [1][1][1], 2)
        local replace = 'box.space.vector_mvcc:replace{%d, ' ..
                        'require("experimental.embedding").new({1, 1})}[1]'
        t.assert_equals(a(replace:format(1)), {1})
        t.assert_equals(b(replace:format(2)), {2})
        t.assert_equals(a:commit(), '')
        t.assert_equals(b:commit(),
                        {{error = 'Transaction has been aborted by conflict'}})
        t.assert_equals(s:get{1}[2], e({1, 1}))
        t.assert_equals(s:get{2}[2], e({0, 1}))
    end)
end

g.test_distant_delete_conflicts_with_index_read = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local proxy = require('test.box.lua.txn_proxy')
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        s:insert{2, e({-1, 0})}
        local reader = proxy.new()
        local writer = proxy.new()
        reader:begin()
        t.assert_equals(reader('box.space.vector_mvcc.index.vec:' ..
                               'select({{1, 0}}, '
                               .. '{iterator="neighbor", limit=1})')[1][1][1],
                        1)
        writer:begin()
        writer('box.space.vector_mvcc:delete{2}')
        t.assert_equals(writer:commit(), '')
        reader('box.space.vector_mvcc:insert{3, ' ..
               'require("experimental.embedding").new({0, 1})}')
        t.assert_equals(reader:commit(),
                        {{error = 'Transaction has been aborted by conflict'}})
        t.assert_equals(s:get{2}, nil)
        t.assert_equals(s:get{3}, nil)
    end)
end

g.test_version_gc_after_reader_finishes = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local complete = fiber.channel(1)
        s:insert{1, e({1, 0})}
        box.begin()
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][2],
                        e({1, 0}))
        fiber.create(function()
            complete:put(pcall(function() s:replace{1, e({0, 1})} end))
        end)
        t.assert_equals(complete:get(), true)
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][2],
                        e({1, 0}))
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:select({{0, 1}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][2],
                        e({0, 1}))
        for i = 1, 64 do
            s:replace{1, e({1 / (i + 1), 1})}
            box.internal.memtx_tx_gc(100)
        end
        t.assert_equals(s.index.vec:select({{0, 1}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        1)
    end)
end

g.test_linearizable_async_space = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        local vec = s.index.vec
        s:insert{1, e({1, 0})}
        local err = {code = box.error.UNSUPPORTED,
                     message = 'space "vector_mvcc" does not support ' ..
                               'linearizable operations'}
        box.begin({txn_isolation = 'linearizable'})
        t.assert_error_covers(err, vec.select, vec, {{1, 0}},
                              {iterator = 'neighbor', limit = 1})
        t.assert_error_covers(err, vec.search, vec, {1, 0}, {limit = 1})
        t.assert_error_covers(err, s.replace, s, {1, e({0, 1})})
        box.rollback()
    end)
end

g.test_neighbor_conflicts_at_prepare = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local writer = require('test.box.lua.txn_proxy').new()
        local s = box.space.vector_mvcc
        s.index.vec:drop()
        local vec = s:create_index('vec', {
            type = 'experimental.vector', distance = 'l2',
            opts = {m = 4, ef_construction = 8, ef_search = 1},
        })
        box.begin()
        for i = 1, 256 do s:insert{i, e({i, 0})} end
        box.commit()

        local function read()
            local opts = {iterator = 'neighbor', limit = 1}
            local rows = vec:select({{5, 0}}, opts)
            t.assert_equals(rows[1][1], 5)
        end
        -- The narrow walk need not visit these distant rows.
        for _, dml in ipairs({
            'insert{257, require("experimental.embedding").new({257, 0})}',
            'replace{250, require("experimental.embedding").new({250, 1})}',
            'delete{250}',
        }) do
            for _, read_first in ipairs({true, false}) do
                for _, commit in ipairs({false, true}) do
                    box.begin()
                    if read_first then read() end
                    t.assert_equals(writer:begin(), '')
                    t.assert_equals(writer('box.space.vector_mvcc:' .. dml ..
                                           '; return true'), {true})
                    if not read_first then read() end
                    if commit then
                        t.assert_equals(writer:commit(), '')
                        t.assert_error_covers({name = 'TRANSACTION_CONFLICT'},
                                              s.insert, s, {300, e({300, 0})})
                        box.rollback()
                        s:delete{257}
                        s:replace{250, e({250, 0})}
                    else
                        t.assert_equals(writer:rollback(), '')
                        s:insert{300, e({300, 0})}
                        box.commit()
                        s:delete{300}
                    end
                end
            end
        end
        writer:close()
    end)
end

g.test_search_returns_only_visible_version = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        box.begin()
        s:replace{1, e({0, 1})}
        t.assert_equals(s.index.vec:stat().slots.embeddings, 2)
        t.assert_equals(s.index.vec:search({1, 0}, {limit = 2}),
                        {{1, e({0, 1})}})
        box.rollback()
    end)
end

g.test_rebuild_preserves_reader_version = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        box.begin()
        t.assert_equals(s.index.vec:select({{1, 0}}, {
            iterator = 'neighbor', limit = 1,
        })[1][2], e({1, 0}))
        local writer = fiber.new(function()
            s:replace{1, e({0, 1})}
            helper.compact_and_wait(s.index.vec)
        end)
        writer:set_joinable(true)
        t.assert(writer:join())
        t.assert_equals(s.index.vec:select({{1, 0}}, {
            iterator = 'neighbor', limit = 1,
        })[1][2], e({1, 0}))
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:select({{0, 1}}, {
            iterator = 'neighbor', limit = 1,
        })[1][2], e({0, 1}))
    end)
end

g.test_rebuild_releases_retired_capacity = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        for i = 1, 64 do
            s:replace{1, e({i, 0})}
            box.internal.memtx_tx_gc(100)
        end
        local before = s.index.vec:stat()
        local result = s.index.vec:select({{64, 0}}, {
            iterator = 'neighbor', limit = 1,
        })
        t.assert_equals(result[1][1], 1)
        helper.compact_and_wait(s.index.vec)
        local after = s.index.vec:stat()
        t.assert_equals(after.versions.live, 1)
        t.assert(after.slots.capacity <= before.slots.capacity)
        t.assert_lt(after.memory.total, before.memory.total)
        t.assert_equals(s.index.vec:select({{64, 0}}, {
            iterator = 'neighbor', limit = 1,
        })[1][1], 1)
    end)
end

g.test_deleted_version_gc_and_reinsert = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        s:delete{1}
        box.internal.memtx_tx_gc(100)
        local stat = s.index.vec:stat()
        t.assert_equals(stat.slots.reusable, 1)
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1}), {})
        s:insert{1, e({0, 1})}
        t.assert_equals(s.index.vec:stat().slots.reusable, 0)
        t.assert_equals(s.index.vec:select({{0, 1}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][2],
                        e({0, 1}))
        helper.compact_and_wait(s.index.vec)
        t.assert_equals(s.index.vec:stat().slots.reusable, 0)
        t.assert_equals(s.index.vec:stat().versions.live, 1)
    end)
end

g.test_gc_during_cooperative_rebuild = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local idx = s.index.vec
        s:insert{1, e({1, 0})}
        local ready, release = fiber.channel(1), fiber.channel(1)
        local reader = fiber.new(function()
            box.begin()
            idx:search({1, 0}, {limit = 1})
            ready:put(true)
            release:get()
            box.rollback()
        end)
        reader:set_joinable(true)
        t.assert(ready:get())
        s:replace{1, e({0, 1})}
        t.assert_gt(idx:stat().versions.retained, 0)
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local rebuilds = helper.start_delayed_compaction(idx)
        release:put(true)
        t.assert(reader:join())
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:stat().versions.retained, 0)
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, rebuilds)
        t.assert_equals(idx:stat().memory.transient, 0)
        t.assert_equals(idx:search({0, 1}, {limit = 1})[1][2], e({0, 1}))
        helper.compact_and_wait(idx)
        t.assert_equals(idx:stat().slots.reusable, 0)
    end)
end

g.test_shared_embedding_keeps_payload_visibility = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local idx = s.index.vec
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'payload', type = 'unsigned'}})
        s:insert{1, e({1, 0}), 10}
        local ready, release = fiber.channel(1), fiber.channel(1)
        local reader = fiber.new(function()
            box.begin()
            t.assert_equals(idx:search({1, 0}, {limit = 1})[1][3], 10)
            ready:put(true)
            release:get()
            local opts = {iterator = 'neighbor', limit = 1}
            t.assert_equals(idx:select({{1, 0}}, opts)[1][3], 10)
            t.assert_equals(idx:search({1, 0}, {
                limit = 1, filter = {field = 'payload', values = {10}},
            })[1][3], 10)
            t.assert_equals(idx:search({1, 0}, {
                limit = 1, filter = {field = 'payload', values = {20}},
            }), {})
            box.rollback()
        end)
        reader:set_joinable(true)
        t.assert(ready:get())
        for i = 1, 100 do s:update(1, {{'=', 3, i + 10}}) end
        t.assert_equals(idx:stat().slots.embeddings, 1)
        t.assert_equals(idx:stat().memory.vectors, 8)
        t.assert_equals(idx:stat().memory.borrowed_vectors, 0)
        t.assert_equals(idx:search({1, 0}, {limit = 1})[1][3], 110)
        helper.compact_and_wait(idx)
        release:put(true)
        t.assert(reader:join())
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:stat().versions.retained, 0)
        t.assert_equals(idx:stat().slots.reusable, 0)
    end)
end

g.test_uncommitted_versions_survive_generation_switch = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local idx = s.index.vec
        s:insert{1, e({1, 0}), 'before'}
        local ready, release = fiber.channel(1), fiber.channel(1)
        local writer = fiber.new(function()
            box.begin()
            s:update(1, {{'=', 3, 'uncommitted'}})
            ready:put(true)
            release:get()
            t.assert_equals(idx:search({1, 0}, {limit = 1})[1][3],
                            'uncommitted')
            box.rollback()
        end)
        writer:set_joinable(true)
        t.assert(ready:get())
        helper.compact_and_wait(idx)
        t.assert_equals(idx:search({1, 0}, {limit = 1})[1][3], 'before')
        release:put(true)
        t.assert(writer:join())
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:search({1, 0}, {limit = 1})[1][3], 'before')
        t.assert_equals(idx:stat().slots.embeddings, 1)
    end)
end

g.test_repeated_coordinates_with_reader_rollback_and_snapshots = function(cg)
    cg.server:exec(function()
        local proxy = require('test.box.lua.txn_proxy')
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        s.index.vec:drop()
        local idx = s:create_index('vec', {
            type = 'experimental.vector', dimension = 2, unique = false,
            parts = {{2, 'embedding'}}, opts = {m = 4, ef_search = 1},
        })
        local a, b = e({1, 0}), e({0, 1})
        local function check(index, coords, payload)
            local opts = {iterator = 'neighbor', limit = 8}
            local rows = index:select({coords}, opts)
            t.assert_equals(rows, {{1, coords, payload}})
        end
        s:insert{1, a, 'first A'}
        local reader = proxy.new()
        reader:begin()
        local read = 'local rows = box.space.vector_mvcc.index.vec:' ..
                     'search({1, 0}, {limit = 8}); return #rows, rows[1][3]'
        t.assert_equals(reader(read), {1, 'first A'})
        s:replace{1, a, 'updated first A'}
        check(idx, a, 'updated first A')
        t.assert_equals(idx:stat().slots.nodes, 1)
        s:replace{1, b, 'B'}
        check(idx, b, 'B')
        t.assert_equals(idx:stat().slots.nodes, 2)
        local rv_b = box.read_view.open()
        s:replace{1, a, 'second A'}
        check(idx, a, 'second A')
        t.assert_equals(idx:stat().slots.nodes, 3)
        t.assert_equals(idx:stat().slots.embeddings, 3)
        box.begin()
        s:replace{1, b, 'uncommitted B'}
        check(idx, b, 'uncommitted B')
        local savepoint = box.savepoint()
        s:replace{1, a, 'uncommitted A'}
        check(idx, a, 'uncommitted A')
        box.rollback_to_savepoint(savepoint)
        check(idx, b, 'uncommitted B')
        box.rollback()
        check(idx, a, 'second A')
        -- Both A nodes match the primary snapshot, but only one may
        -- contribute to limit or search width.
        s:insert{2, b, 'other'}
        local rv_a = box.read_view.open()
        local function check_distinct()
            local frozen = rv_a.space.vector_mvcc.index.vec
            local opts = {iterator = 'neighbor', limit = 2}
            t.assert_equals(frozen:select({a}, opts), {
                {1, a, 'second A'}, {2, b, 'other'},
            })
        end
        rv_a:with(check_distinct)
        t.assert_equals(reader(read), {1, 'first A'})
        t.assert_equals(reader:commit(), '')
        reader:close()
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:stat().slots.embeddings, 2)
        s:delete{1}
        s:delete{2}
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:stat().slots.embeddings, 0)
        s:insert{2, b, 'reused slot'}
        idx:drop()
        rv_b:with(function()
            check(rv_b.space.vector_mvcc.index.vec, b, 'B')
        end)
        rv_a:with(check_distinct)
        rv_b:close()
        rv_a:close()
    end)
end
