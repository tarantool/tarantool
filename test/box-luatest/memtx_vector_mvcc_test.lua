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
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        s:insert{1, vector}
        box.begin()
        local before = s.index.vec:vector_search(vector, {limit = 1})
        t.assert_equals(before[1][2], e({1, 0}))
        fiber.create(function()
            complete:put(pcall(function()
                s:replace{1, e({0, 1})}
                local current = s.index.vec:vector_search(vector, {limit = 2})
                t.assert_equals(#current, 1)
                t.assert_equals(current[1][2], e({0, 1}))
            end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:vector_search(vector, {limit = 1})
        box.rollback()
        t.assert_equals(after[1][2], e({1, 0}))
    end)
end

g.test_reader_keeps_deleted_version = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        s:insert{1, vector}
        box.begin()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
        fiber.create(function()
            complete:put(pcall(function()
                s:delete{1}
                local current = s.index.vec:vector_search(vector, {limit = 1})
                t.assert_equals(current, {})
            end))
        end)
        t.assert_equals(complete:get(), true)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1}), {})
    end)
end

g.test_bucket_and_primary_key_versions = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'bucket_id', type = 'unsigned'}})
        s:insert{1, vector, 1}
        box.begin()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][3], 1)
        fiber.create(function()
            complete:put(pcall(function()
                s:replace{1, e({1, 0}), 2}
                s:delete{1}
                s:insert{2, e({1, 0}), 3}
                local current = s.index.vec:vector_search(vector, {limit = 2})
                t.assert_equals(#current, 1)
                t.assert_equals(current[1]:totable(), {2, e({1, 0}), 3})
            end))
        end)
        t.assert_equals(complete:get(), true)
        local old = s.index.vec:vector_search(vector, {limit = 2})
        t.assert_equals(#old, 1)
        t.assert_equals(old[1]:totable(), {1, e({1, 0}), 1})
        box.rollback()
    end)
end

g.test_read_your_writes = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        local vector = e({1, 0})
        box.begin()
        s:insert{1, vector}
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
        s:replace{1, e({0, 1})}
        local current = s.index.vec:vector_search(vector, {limit = 2})
        t.assert_equals(#current, 1)
        t.assert_equals(current[1][2], e({0, 1}))
        s:delete{1}
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1}), {})
        box.rollback()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1}), {})
    end)
end

g.test_search_own_changes = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        local vector = e({0, 0})
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'payload', type = 'string'},
                  {name = 'bucket', type = 'unsigned', is_nullable = true}})
        s.index.vec:alter{distance = 'euclid'}
        for i = 1, 40 do s:insert{i, e({i, 0}), 'old'} end
        box.begin()
        local opts = {limit = 1, filter = {field = 'bucket', values = {1}}}
        s:replace{1, e({100, 0}), 'new', 1}
        t.assert_equals(s.index.vec:vector_search(vector, opts), {s:get{1}})
        local rows = s.index.vec:vector_search(vector, {limit = 40})
        t.assert_equals(rows[1][1], 2)
        t.assert_equals(rows[#rows][1], 1)
        box.rollback()
        t.assert_equals(s.index.vec:vector_search(vector, opts), {})
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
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
            local visible = s.index.vec:vector_search(e({1, 0}), {limit = 3})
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

g.test_empty_search_tracks_index = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        box.begin()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1}), {})
        fiber.create(function()
            complete:put(pcall(function() s:insert{1, vector} end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:vector_search(vector, {limit = 1})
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
        -- Empty searches register a gap in each index.
        reader:begin()
        local read = 'box.space.vector_mvcc.index.%s:vector_search(' ..
                     'require("experimental.embedding").new({1, 0}), ' ..
                     '{limit = 1})'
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
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        s:insert{1, e({0.8, 0.2})}
        s:insert{2, e({-1, 0})}
        box.begin()
        local before = s.index.vec:vector_search(vector, {limit = 1})
        t.assert_equals(before[1][1], 1)
        fiber.create(function()
            complete:put(pcall(function() s:replace{2, e({1, 0})} end))
        end)
        t.assert_equals(complete:get(), true)
        local after = s.index.vec:vector_search(vector, {limit = 1})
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
        local read = 'box.space.vector_mvcc.index.vec:vector_search(' ..
                     'require("experimental.embedding").new({1, 0}), ' ..
                     '{limit = 1})'
        t.assert_equals(a(read), {{}})
        t.assert_equals(b(read), {{}})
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
        local read = 'box.space.vector_mvcc.index.vec:vector_search(' ..
                     'require("experimental.embedding").new({%d, %d}), ' ..
                     '{limit = 1})'
        t.assert_equals(a(read:format(1, 0))[1][1][1], 1)
        t.assert_equals(b(read:format(0, 1))[1][1][1], 2)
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

g.test_delete_of_visited_candidate_conflicts_with_index_read = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local proxy = require('test.box.lua.txn_proxy')
        local s = box.space.vector_mvcc
        s:insert{1, e({1, 0})}
        s:insert{2, e({-1, 0})}
        local reader = proxy.new()
        local writer = proxy.new()
        reader:begin()
        local read = 'box.space.vector_mvcc.index.vec:vector_search(' ..
                     'require("experimental.embedding").new({1, 0}), ' ..
                     '{limit = 1})'
        t.assert_equals(reader(read)[1][1][1], 1)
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
        local vector = e({1, 0})
        local complete = fiber.channel(1)
        s:insert{1, vector}
        box.begin()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][2],
                        e({1, 0}))
        fiber.create(function()
            complete:put(pcall(function() s:replace{1, e({0, 1})} end))
        end)
        t.assert_equals(complete:get(), true)
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][2],
                        e({1, 0}))
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:vector_search(e({0, 1}), {limit = 1})[1][2],
                        e({0, 1}))
        for i = 1, 64 do
            s:replace{1, e({1 / (i + 1), 1})}
            box.internal.memtx_tx_gc(100)
        end
        local rows = s.index.vec:vector_search(e({0, 1}), {limit = 1})
        t.assert_equals(rows[1][1], 1)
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
        t.assert_error_covers(err, vec.vector_search, vec, e({1, 0}),
                              {limit = 1})
        t.assert_error_covers(err, s.replace, s, {1, e({0, 1})})
        box.rollback()
    end)
end

g.test_neighbor_full_scan_conflicts = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local writer = require('test.box.lua.txn_proxy').new()
        local s = box.space.vector_mvcc
        s.index.vec:drop()
        local vec = s:create_index('vec', {
            type = 'experimental.vector', distance = 'euclid',
            connectivity = 4, ef_construction = 8, ef_search = 1,
        })
        box.begin()
        for i = 1, 256 do s:insert{i, e({i, 0})} end
        box.commit()

        local function read()
            local rows = vec:vector_search(e({5, 0}), {limit = 1})
            t.assert_equals(rows[1][1], 5)
        end
        -- The narrow search misses these rows. Only an insertion at a new
        -- index position after the search can conflict with its full scan.
        local id = 200
        local stmt = 'local id = %d; local e = ' ..
                     'require("experimental.embedding").new; ' ..
                     'box.space.vector_mvcc:%s; return true'
        for _, change in ipairs({
            {'insert{id + 256, e({id, 1})}', true},
            {'replace{id, e({id, 1})}', true},
            {'update(id, {{"=", 3, 42}})', false},
            {'delete{id}', false},
        }) do
            local dml, new_position = unpack(change)
            for _, read_first in ipairs({true, false}) do
                for _, commit in ipairs({false, true}) do
                    -- A rolled back insert may retain its graph entry.
                    id = id + 1
                    box.begin()
                    if read_first then read() end
                    t.assert_equals(writer:begin(), '')
                    t.assert_equals(writer(stmt:format(id, dml)), {true})
                    if not read_first then read() end
                    if commit then
                        t.assert_equals(writer:commit(), '')
                    else
                        t.assert_equals(writer:rollback(), '')
                    end
                    if commit and read_first and new_position then
                        t.assert_error_covers({name = 'TRANSACTION_CONFLICT'},
                                              s.insert, s, {300, e({300, 0})})
                        box.rollback()
                    else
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
        t.assert_equals(s.index.vec:vector_search(e({1, 0}), {limit = 2}),
                        {{1, e({0, 1})}})
        box.rollback()
    end)
end

g.test_reuse_across_vector_indexes = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        local first = s.index.vec
        local second = s:create_index('vec2', {
            id = 7, type = 'experimental.vector', parts = {{3, 'embedding'}},
        })
        local a, b = e({1, 0}), e({0, 1})
        local old = s:insert{1, a, a}
        box.begin()
        -- Only the second index can reuse the previous tuple's node.
        local new = s:replace{1, b, a}
        t.assert_equals(first:stat().slots.nodes, 2)
        t.assert_equals(second:stat().slots.nodes, 1)
        t.assert_equals(second:vector_search(a, {limit = 1}), {new})
        box.rollback()
        t.assert_equals(first:vector_search(a, {limit = 1}), {old})
        t.assert_equals(second:vector_search(a, {limit = 1}), {old})
        -- Dropping the first index changes vec2's dense ID from 2 to 1.
        first:drop()
        new = s:replace{1, b, a}
        t.assert_equals(second:stat().slots.nodes, 1)
        t.assert_equals(second:vector_search(a, {limit = 1}), {new})
    end)
end

g.test_rebuild_preserves_reader_version = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_mvcc
        local vector = e({1, 0})
        s:insert{1, vector}
        box.begin()
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][2],
                        e({1, 0}))
        local writer = fiber.new(function()
            s:replace{1, e({0, 1})}
            helper.compact_and_wait(s.index.vec)
        end)
        writer:set_joinable(true)
        t.assert(writer:join())
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][2],
                        e({1, 0}))
        box.rollback()
        box.internal.memtx_tx_gc(100)
        t.assert_equals(s.index.vec:vector_search(e({0, 1}), {limit = 1})[1][2],
                        e({0, 1}))
    end)
end

g.test_rebuild_releases_retired_capacity = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local s = box.space.vector_mvcc
        local vector = e({64, 0})
        for i = 1, 64 do
            s:replace{1, e({i, 0})}
            box.internal.memtx_tx_gc(100)
        end
        local before = s.index.vec:stat()
        local result = s.index.vec:vector_search(vector, {limit = 1})
        t.assert_equals(result[1][1], 1)
        helper.compact_and_wait(s.index.vec)
        local after = s.index.vec:stat()
        t.assert_equals(after.versions.live, 1)
        t.assert(after.slots.capacity <= before.slots.capacity)
        t.assert_lt(after.memory.total, before.memory.total)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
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
        t.assert_equals(s.index.vec:vector_search(e({1, 0}), {limit = 1}), {})
        s:insert{1, e({0, 1})}
        t.assert_equals(s.index.vec:stat().slots.reusable, 0)
        t.assert_equals(s.index.vec:vector_search(e({0, 1}), {limit = 1})[1][2],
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
            idx:vector_search(e({1, 0}), {limit = 1})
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
        t.assert_equals(idx:vector_search(e({0, 1}), {limit = 1})[1][2],
                        e({0, 1}))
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
        local vector = e({1, 0})
        local idx = s.index.vec
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'payload', type = 'unsigned'}})
        s:insert{1, vector, 10}
        local ready, release = fiber.channel(1), fiber.channel(1)
        local reader = fiber.new(function()
            box.begin()
            t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 10)
            ready:put(true)
            release:get()
            t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 10)
            t.assert_equals(idx:vector_search(vector, {
                limit = 1, filter = {field = 'payload', values = {10}},
            })[1][3], 10)
            t.assert_equals(idx:vector_search(vector, {
                limit = 1, filter = {field = 'payload', values = {20}},
            }), {})
            box.rollback()
        end)
        reader:set_joinable(true)
        t.assert(ready:get())
        for i = 1, 100 do s:update(1, {{'=', 3, i + 10}}) end
        t.assert_equals(idx:stat().slots.embeddings, 1)
        t.assert_equals(idx:stat().memory.vectors, 8)
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 110)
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
        local vector = e({1, 0})
        local idx = s.index.vec
        s:insert{1, vector, 'before'}
        local ready, release = fiber.channel(1), fiber.channel(1)
        local writer = fiber.new(function()
            box.begin()
            s:update(1, {{'=', 3, 'uncommitted'}})
            ready:put(true)
            release:get()
            t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3],
                            'uncommitted')
            box.rollback()
        end)
        writer:set_joinable(true)
        t.assert(ready:get())
        helper.compact_and_wait(idx)
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 'before')
        release:put(true)
        t.assert(writer:join())
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 'before')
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
            parts = {{2, 'embedding'}}, connectivity = 4, ef_search = 1,
        })
        local a, b = e({1, 0}), e({1, 1})
        local function check(coords, payload)
            local rows = idx:vector_search(coords, {limit = 8})
            t.assert_equals(rows, {{1, coords, payload}})
        end
        s:insert{1, a, 'first A'}
        local reader = proxy.new()
        reader:begin()
        local read = 'local e = require("experimental.embedding").new; ' ..
                     'local rows = box.space.vector_mvcc.index.vec:' ..
                     'vector_search(e({1, 0}), {limit = 8}); ' ..
                     'return #rows, rows[1][3]'
        t.assert_equals(reader(read), {1, 'first A'})
        s:replace{1, a, 'updated first A'}
        check(a, 'updated first A')
        t.assert_equals(idx:stat().slots.nodes, 1)
        s:replace{1, b, 'B'}
        check(b, 'B')
        t.assert_equals(idx:stat().slots.nodes, 2)
        local rv_b = box.read_view.open()
        s:replace{1, a, 'second A'}
        check(a, 'second A')
        t.assert_equals(idx:stat().slots.nodes, 3)
        t.assert_equals(idx:stat().slots.embeddings, 3)
        box.begin()
        s:replace{1, b, 'uncommitted B'}
        check(b, 'uncommitted B')
        local savepoint = box.savepoint()
        s:replace{1, a, 'uncommitted A'}
        check(a, 'uncommitted A')
        box.rollback_to_savepoint(savepoint)
        check(b, 'uncommitted B')
        box.rollback()
        check(a, 'second A')
        -- Both A nodes match the primary snapshot, but only one may
        -- contribute to limit or search width.
        s:insert{2, b, 'other'}
        local rv_a = box.read_view.open()
        local function check_distinct()
            local frozen = rv_a.space.vector_mvcc.index.vec
            t.assert_equals(frozen:vector_search(a, {limit = 2}), {
                {1, a, 'second A'}, {2, b, 'other'},
            })
            -- The old B node for tuple 1 differs from A only at the end.
            t.assert_equals(frozen:vector_search(b, {limit = 1}),
                            {{2, b, 'other'}})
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
            local frozen = rv_b.space.vector_mvcc.index.vec
            t.assert_equals(frozen:vector_search(b, {limit = 8}), {{1, b, 'B'}})
        end)
        rv_a:with(check_distinct)
        rv_b:close()
        rv_a:close()
    end)
end
