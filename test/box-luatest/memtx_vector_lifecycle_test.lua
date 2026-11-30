local server = require('luatest.server')
local t = require('luatest')

local g = t.group()
local g_mvcc = t.group('memtx_vector_lifecycle_mvcc')

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g_mvcc.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

local function create_space(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_lifecycle')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'euclid', unique = false,
                               ef_search = 32,
                               parts = {{2, 'embedding'}}})
    end)
end

local function drop_space(cg)
    cg.server:exec(function()
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_WAL_WRITE', false)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
            box.error.injection.set('ERRINJ_VECTOR_REBUILD_GC_DELAY', false)
            box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
        end
        if box.space.vector_lifecycle ~= nil then
            box.space.vector_lifecycle:drop()
        end
    end)
end

for _, group in ipairs({g, g_mvcc}) do
    group.before_each(create_space)
    group.after_each(drop_space)
    group.after_all(function(cg)
        cg.server:drop()
    end)
end

g.test_statistics = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({1, 0})
        s:insert{1, vector}
        s:insert{2, embedding.new({0, 1})}
        s.index.vec:vector_search(vector, {
            limit = 1,
            filter = {field = 'id', values = {2}},
        })
        local stat = s.index.vec:stat()
        t.assert_equals(stat.config.dimension, 2)
        t.assert_equals(stat.config.distance, 'euclid')
        t.assert_equals(stat.config.scalar, 'float32')
        t.assert_equals(stat.config.numeric_contract, 'f32_f64_v1')
        t.assert_equals(stat.limits, {
            dimension = 4096, limit = 1024, ef_search = 8192,
            filter_values = 65536, timeout = 30, default_timeout = 1,
            work = 2^32,
        })
        t.assert_equals(stat.versions.live, 2)
        t.assert(stat.slots.capacity >= 2)
        t.assert_equals(stat.search.requests, 1)
        t.assert(stat.search.filtered_candidates >= 1)
        t.assert_equals(stat.search.visited_candidates, 2)
        t.assert(stat.search.work > stat.search.visited_candidates)
        t.assert_equals(stat.hnsw.layers, 1)
        t.assert(stat.hnsw.expanded_nodes > 0)
        t.assert(stat.hnsw.restarts >= 0)
        t.assert(stat.search.duration_ns > 0)
        local duration = stat.search.duration_ns
        s.index.vec:vector_search(vector, {limit = 0})
        t.assert(s.index.vec:stat().search.duration_ns > duration)
        duration = s.index.vec:stat().search.duration_ns
        t.assert_error_covers({type = 'IllegalParams'},
                              s.index.vec.vector_search, s.index.vec,
                              embedding.new({1}), {limit = 1})
        t.assert_error_covers({code = box.error.TIMEOUT},
                              s.index.vec.vector_search, s.index.vec, vector,
                              {limit = 1, timeout = 1e-12})
        stat = s.index.vec:stat()
        t.assert_equals(stat.search.requests, 4)
        t.assert_equals(stat.search.errors, 2)
        t.assert_equals(stat.search.timeouts, 1)
        t.assert(stat.search.duration_ns > duration)
        t.assert_equals(stat.memory.total, s.index.vec:bsize())
        local categories = stat.memory.graph + stat.memory.vectors +
                           stat.memory.lookup
        t.assert_equals(categories, stat.memory.total)

        local values = {}
        for i = 1, 256 do values[i] = i end
        s.index.vec:vector_search(vector, {
            limit = 0, filter = {field = 'id', values = values},
        })
        stat = s.index.vec:stat()
        t.assert_ge(stat.memory.temporary_peak, 256 * 8)
        box.stat.reset()
        local reset = s.index.vec:stat()
        for _, v in pairs(reset.search) do t.assert_equals(v, 0) end
        t.assert_equals(reset.hnsw.expanded_nodes, 0)
        t.assert_equals(reset.hnsw.restarts, 0)
        t.assert_equals(reset.hnsw.generation, stat.hnsw.generation)
        t.assert_equals(reset.memory, stat.memory)
        t.assert_equals(reset.slots, stat.slots)
    end)
end

g.test_read_view_preserves_statistics = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_lifecycle
        s:insert{1, e({1, 0})}
        s:insert{2, e({0, 1})}
        local stat = s.index.vec:stat()
        local rv = box.read_view.open()
        local memory = s.index.vec:stat().memory
        t.assert_gt(memory.read_views, 0)
        t.assert_equals(memory.total, stat.memory.total + memory.read_views)
        rv:with(function()
            local idx = rv.space.vector_lifecycle.index.vec
            local rows = idx:vector_search(e({1, 0}), {limit = 2})
            t.assert_equals(rows, {{1, e({1, 0})}, {2, e({0, 1})}})
        end)
        rv:close()
        local after = s.index.vec:stat()
        t.assert_equals(after.memory, stat.memory)
        t.assert_equals(after.search, stat.search)
        t.assert_equals(after.hnsw, stat.hnsw)
    end)
end

g.test_retired_slots_are_reused = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({0, 1})
        s:insert{1, embedding.new({1, 0})}
        s:delete{1}
        local stat = s.index.vec:stat()
        t.assert_equals(stat.slots.reusable, 1)
        s:insert{2, vector}
        t.assert_equals(s.index.vec:stat().slots.reusable, 0)
        box.begin()
        s:replace{2, embedding.new({2, 0})}
        box.rollback()
        t.assert_equals(s.index.vec:stat().slots.reusable, 1)
        t.assert_equals(s:get{2}[2], embedding.new({0, 1}))
        helper.compact_and_wait(s.index.vec)
        stat = s.index.vec:stat()
        t.assert_equals(stat.slots.reusable, 0)
        t.assert_equals(stat.memory.vectors, 8)
        t.assert_equals(stat.versions.retired, 0)
        t.assert_equals(stat.versions.live, 1)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][2],
                        embedding.new({0, 1}))
    end)
end

g.test_snapshot_then_wal_updates = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
        box.snapshot()
        s:replace{2, embedding.new({0.9, 0.1})}
        s:delete{1}
        s:insert{3, embedding.new({1, 0})}
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.vector_lifecycle
        local e = require('experimental.embedding').new
        local rows, _, distances = s.index.vec:vector_search(e({1, 0}), {
            limit = 3, with_distance = true,
        })
        t.assert_equals(#rows, 2)
        t.assert_equals({rows[1][1], distances[1]}, {3, 0})
        t.assert_equals(rows[2][1], 2)
    end)
end

g.test_cooperative_rebuild_and_recovery = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local fiber = require('fiber')
        local s = box.schema.space.create('vector_recovery_large')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        local idx = s:create_index('vec', {
            type = 'experimental.vector', dimension = 16, unique = false,
            parts = {{2, 'embedding'}},
        })
        for id = 1, 1000 do
            local vector = {}
            for j = 1, 16 do
                vector[j] = ((id * 37 + j * 19) % 1000) / 500 - 1
            end
            s:insert{id, embedding.new(vector)}
        end
        local ticks = 0
        local running = true
        local heartbeat = fiber.new(function()
            while running do
                ticks = ticks + 1
                fiber.sleep(0)
            end
        end)
        heartbeat:set_joinable(true)
        helper.compact_and_wait(idx)
        running = false
        t.assert(heartbeat:join())
        t.assert_gt(ticks, 1)
        t.assert_equals(idx:stat().slots.embeddings, 1000)
        t.assert_equals(idx:stat().memory.transient, 0)
        local vector = s:get{1}[2]
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][2], vector)
        box.snapshot()
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.vector_recovery_large
        t.assert_equals(s:len(), 1000)
        t.assert_equals(s.index.vec:stat().versions.live, 1000)
        s:drop()
    end)
end

g.test_rebuild_failure_and_generation_switch = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({20, 0})
        for i = 1, 20 do
            s:insert{i, embedding.new({i, 0})}
        end
        local generation = s.index.vec:stat().hnsw.generation
        if t.tarantool.is_debug_build() then
            local before = s.index.vec:bsize()
            local errors = s.index.vec:stat().maintenance.errors
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
            s.index.vec:compact()
            t.helpers.retrying({}, function()
                t.assert_equals(s.index.vec:stat().maintenance.errors,
                                errors + 1)
            end)
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
            t.assert_equals(s.index.vec:stat().hnsw.generation, generation)
            t.assert_equals(s.index.vec:bsize(), before)
            local rows = s.index.vec:vector_search(vector, {limit = 1})
            t.assert_equals(rows[1][1], 20)
        end
        helper.compact_and_wait(s.index.vec)
        t.assert_not_equals(s.index.vec:stat().hnsw.generation,
                            generation)
        t.assert_equals(s.index.vec:stat().memory.maintenance_reserved, 0)
        t.assert_equals(s.index.vec:stat().maintenance.rebuilds, 1)
        box.stat.reset()
        local maintenance = s.index.vec:stat().maintenance
        t.assert_equals(maintenance.rebuilds, 0)
        t.assert_equals(maintenance.errors, 0)
        t.assert_equals(s.index.vec:stat().slots.embeddings, 20)
        local rows = s.index.vec:vector_search(vector, {limit = 1})
        t.assert_equals(rows[1][1], 20)
    end)
end

g.test_rebuild_access_and_definition = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local s = box.space.vector_lifecycle
        local idx = s.index.vec
        local definition = box.space._index:get{s.id, idx.id}
        local generation = idx:stat().hnsw.generation
        local user = 'vector_rebuilder'
        box.schema.user.create(user)
        box.session.su(user, function()
            t.assert_error_covers({code = box.error.ACCESS_DENIED},
                                  idx.compact, idx)
        end)
        t.assert_equals(idx:stat().hnsw.generation, generation)
        box.schema.user.grant(user, 'read', 'space', s.name)
        box.session.su(user, function()
            box.begin()
            idx:compact()
            t.assert(box.is_in_txn())
            box.rollback()
        end)
        helper.wait_for_compaction(idx, 0)
        box.schema.user.drop(user)
        t.assert_not_equals(idx:stat().hnsw.generation, generation)
        t.assert_equals(box.space._index:get{s.id, idx.id}, definition)
    end)
end

g.test_rebuild_midway_oom = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({20, 0})
        for i = 1, 20 do
            s:insert{i, embedding.new({i, 0})}
        end
        local failures = 0
        for countdown = 0, 48 do
            local generation = s.index.vec:stat().hnsw.generation
            local previous = s.index.vec:stat().maintenance
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', countdown)
            s.index.vec:compact()
            t.helpers.retrying({}, function()
                local m = s.index.vec:stat().maintenance
                t.assert_equals(m.errors + m.rebuilds,
                                previous.errors + previous.rebuilds + 1)
            end)
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
            if s.index.vec:stat().maintenance.errors > previous.errors then
                failures = failures + 1
                t.assert_equals(s.index.vec:stat().hnsw.generation,
                                generation)
            end
            local rows = s.index.vec:vector_search(vector, {limit = 1})
            t.assert_equals(rows[1][1], 20)
        end
        t.assert_gt(failures, 10)
    end)
end

g.test_rebuild_small_graph_at_max_construction_width = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local s = box.space.vector_lifecycle
        local e = require('experimental.embedding').new
        s.index.vec:drop()
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               parts = {{2, 'embedding'}},
                               connectivity = 64, ef_construction = 8192})
        s:insert{1, e({1, 2})}
        local before = s.index.vec:stat().hnsw.generation
        helper.compact_and_wait(s.index.vec)
        t.assert_not_equals(s.index.vec:stat().hnsw.generation, before)
        t.assert_equals(s.index.vec:vector_search(e({1, 2}), {limit = 1}),
                        {{1, e({1, 2})}})
    end)
end

g.test_failed_truncate_preserves_index = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({1, 0})
        s:insert{1, vector}
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
        local ok = pcall(function() s:truncate() end)
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_equals(ok, false)
        t.assert_equals(s:get{1}[2], embedding.new({1, 0}))
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
    end)
end

g.test_rebuild_yields_and_accounts_generations = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local idx = box.space.vector_lifecycle.index.vec
        for i = 1, 20 do
            box.space.vector_lifecycle:insert{i, embedding.new({i, 0})}
        end
        local generation = idx:stat().hnsw.generation
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local previous = helper.start_delayed_compaction(idx)
        local stat = idx:stat()
        t.assert(stat.maintenance.running)
        t.assert_equals(stat.hnsw.generation, generation)
        local memory = stat.memory
        t.assert_gt(memory.transient, 0)
        local current = memory.graph + memory.vectors + memory.lookup
        t.assert_equals(memory.total, current + memory.transient)
        local vector = embedding.new({20, 0})
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][1], 20)
        idx:compact()
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_equals(idx:stat().maintenance.rebuilds, previous + 1)
        t.assert_not_equals(idx:stat().hnsw.generation, generation)
        t.assert_equals(idx:stat().memory.transient, 0)
    end)
end

g.test_rebuild_conflict_and_drop = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local a, b = embedding.new({1, 0}), embedding.new({2, 0})
        s:insert{1, a}
        local actions = {'gc', 'truncate', 'drop'}
        for _, action in ipairs(actions) do
            local idx = s.index.vec
            local generation = idx:stat().hnsw.generation
            box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
            local previous = helper.start_delayed_compaction(idx)
            if action == 'gc' then
                box.internal.memtx_tx_gc(1000)
                s:delete{1}
                s:insert{1, b}
            elseif action == 'truncate' then
                s:truncate()
            else
                idx:drop()
            end
            box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
            if action == 'truncate' then
                t.assert_equals(s.index.vec:vector_search(a, {limit = 1}), {})
                s:insert{1, b}
            elseif action ~= 'drop' then
                helper.wait_for_compaction(idx, previous)
                t.assert_not_equals(idx:stat().hnsw.generation, generation)
                t.assert_equals(idx:stat().memory.transient, 0)
                t.assert_equals(idx:vector_search(b, {limit = 1})[1][2], b)
                helper.compact_and_wait(idx)
            end
        end
    end)
end

g.test_nonvector_updates_share_embedding = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({1, 0})
        s:insert{1, vector, 'first'}
        s:update(1, {{'=', 3, 'second'}})
        local before = s.index.vec:stat()
        for i = 1, 1000 do s:update(1, {{'=', 3, tostring(i)}}) end
        local after = s.index.vec:stat()
        t.assert_equals(after.slots.embeddings, 1)
        t.assert_equals(after.slots.capacity, before.slots.capacity)
        t.assert_equals(after.memory.vectors, before.memory.vectors)
        t.assert_equals(after.memory.total, before.memory.total)
        t.assert_equals(after.slots.reusable, 0)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][3],
                        '1000')
        s:update(1, {{'=', 2, embedding.new({1 + 1e-9, 0})}})
        t.assert_equals(s.index.vec:stat().slots.embeddings, 1)
        t.assert_equals(s.index.vec:stat().slots.reusable, 0)
    end)
end

g.test_rebuild_mirrors_dml_and_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        for i = 1, 20 do s:insert{i, embedding.new({i, 0})} end
        local idx = s.index.vec
        local generation = idx:stat().hnsw.generation
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local previous = helper.start_delayed_compaction(idx)
        s:replace{1, embedding.new({100, 0})}
        s:delete(2)
        s:insert{100, embedding.new({200, 0})}
        s:update(3, {{'=', 3, 'payload'}})
        box.begin()
        s:replace{4, embedding.new({400, 0})}
        box.rollback()
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_not_equals(idx:stat().hnsw.generation, generation)
        for _, case in ipairs({{100, 1}, {200, 100}, {4, 4}}) do
            local vector = embedding.new({case[1], 0})
            local rows = idx:vector_search(vector, {limit = 1})
            t.assert_equals(rows[1][1], case[2])
        end
        local rows = idx:vector_search(embedding.new({3, 0}), {limit = 1})
        t.assert_equals(rows[1][3], 'payload')
        t.assert_equals(s:get(2), nil)
        t.assert_equals(idx:stat().memory.transient, 0)
    end)
end

g.test_wal_rollback_during_rebuild = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local fiber = require('fiber')
        local inject = box.error.injection.set
        local e = require('experimental.embedding').new
        local s = box.space.vector_lifecycle
        local idx = s.index.vec
        local old = s:insert{1, e({1, 0})}
        for _, publish_first in ipairs({false, true}) do
            inject('ERRINJ_VECTOR_REBUILD_DELAY', true)
            local previous = helper.start_delayed_compaction(idx)
            inject('ERRINJ_WAL_DELAY', true)
            local writer = fiber.create(s.replace, s, {1, e({2, 0})})
            writer:set_joinable(true)
            if publish_first then
                inject('ERRINJ_VECTOR_REBUILD_DELAY', false)
                helper.wait_for_compaction(idx, previous)
            end
            inject('ERRINJ_WAL_WRITE', true)
            inject('ERRINJ_WAL_DELAY', false)
            local ok, err = writer:join()
            inject('ERRINJ_WAL_WRITE', false)
            if not publish_first then
                inject('ERRINJ_VECTOR_REBUILD_DELAY', false)
                helper.wait_for_compaction(idx, previous)
            end
            t.assert_not(ok)
            t.assert_equals(err.code, box.error.WAL_IO)
            local rows, _, distances = idx:vector_search(old[2], {
                limit = 2, with_distance = true,
            })
            t.assert_equals(rows, {old})
            t.assert_equals(distances, {0})
            t.assert_equals(idx:stat().slots.embeddings, 1)
        end
    end)
end

g.test_rebuild_preserves_entry_after_secondary_failure = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local e = require('experimental.embedding').new
        local inject = box.error.injection.set
        local s = box.space.vector_lifecycle
        local idx = s.index.vec
        s:create_index('vec2', {type = 'experimental.vector', dimension = 2,
                                unique = false, parts = {{3, 'embedding'}}})
        local row = s:insert{1, e({1, 0}), e({0, 1})}
        inject('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local previous = helper.start_delayed_compaction(idx)
        -- The second VECTOR rejects the tuple after the first has
        -- replaced the only entry still waiting to be rebuilt.
        local ok, err = pcall(s.replace, s, {1, e({0, 1}), e({1})})
        local admitted = idx:stat().maintenance.admitted
        inject('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_not(ok)
        t.assert_equals(err.type, 'IllegalParams')
        t.assert_equals(idx:vector_search(row[2], {limit = 1}), {row})
        -- The builder admitted the new node before the second index failed.
        -- Restoring the old node does not consume another admission.
        t.assert_equals(admitted, 1)
    end)
end

g.test_rebuild_bounds_concurrent_growth = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local fiber = require('fiber')
        local s = box.space.vector_lifecycle
        s:insert{1, embedding.new({0, 0})}
        local idx = s.index.vec
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local previous = helper.start_delayed_compaction(idx)
        local limit = idx:stat().maintenance.admission_limit
        local last = embedding.new({limit, 0})
        local extra = embedding.new({limit + 1, 0})
        for i = 1, limit do s:replace{1, embedding.new({i, 0})} end
        box.begin()
        s:delete{1}
        fiber.set_slice(0)
        while pcall(fiber.check_slice) do end
        box.rollback()
        fiber.set_slice(1)
        t.assert_equals(idx:stat().maintenance.admitted, limit)
        local ok, err = pcall(s.replace, s, {1, extra})
        t.assert_equals(ok, false)
        t.assert_equals(err.type, 'OutOfMemory')
        s:update(1, {{'=', 3, 'still available'}})
        t.assert_equals(embedding.totable(
            idx:vector_search(last, {limit = 1})[1][2])[1],
                        limit)
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_equals(embedding.totable(
            idx:vector_search(last, {limit = 1})[1][2]), {limit, 0})
        s:replace{1, extra}
        t.assert_equals(embedding.totable(
            idx:vector_search(extra, {limit = 1})[1][2])[1],
                        limit + 1)
    end)
end

g.test_reuse_bounds_churn = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local fiber = require('fiber')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({512, 1})
        for i = 1, 8 do s:insert{i, embedding.new({i, 0})} end
        for i = 1, 512 do
            s:replace{1, embedding.new({i, 1})}
            if i % 8 == 0 then
                local slots = s.index.vec:stat().slots
                t.assert_le(slots.nodes, slots.embedding_peak)
                fiber.sleep(0)
            end
        end
        t.helpers.retrying({timeout = 10}, function()
            t.assert_equals(s.index.vec:stat().maintenance.running, false)
        end)
        local stat = s.index.vec:stat()
        t.assert_le(stat.slots.nodes, stat.slots.embedding_peak)
        t.assert_lt(stat.slots.reusable, 128)
        t.assert_le(stat.slots.capacity, 256)
        t.assert_le(stat.memory.vectors, 8 * 256)
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
    end)
end

g_mvcc.test_reuse_with_delayed_maintenance = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local inject = box.error.injection.set
        local s = box.space.vector_lifecycle
        local idx = s.index.vec
        for i = 1, 128 do s:insert{i, e({i, 0}), 'old'} end
        inject('ERRINJ_VECTOR_REBUILD_DELAY', true)
        for i = 1, 64 do s:delete{i} end
        box.internal.memtx_tx_gc(1000)
        t.helpers.retrying({}, function()
            t.assert(idx:stat().maintenance.running)
        end)
        local nodes = idx:stat().slots.nodes
        for i = 1, 16 do
            s:insert{i, e({i, 0}), 'reused'}
        end
        t.assert_equals(idx:stat().slots.nodes, nodes)
        inject('ERRINJ_VECTOR_REBUILD_DELAY', false)
        t.helpers.retrying({}, function()
            t.assert_equals(idx:stat().maintenance.rebuilds, 1)
        end)
        t.assert_equals(idx:vector_search(e({1, 0}), {limit = 1}), {s:get{1}})
    end)
end

g.test_automatic_compaction_threshold = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        for _, size in ipairs({128, 512}) do
            s:truncate()
            local idx = s.index.vec
            for i = 1, size do s:insert{i, embedding.new({i, 0})} end
            local rebuilds = idx:stat().maintenance.rebuilds
            local threshold = math.max(64, size / 4)
            for i = 1, threshold - 1 do s:delete{i} end
            t.assert_equals(idx:stat().maintenance.rebuilds, rebuilds)
            t.assert_equals(idx:stat().maintenance.running, false)
            s:delete{threshold}
            t.helpers.retrying({}, function()
                t.assert_equals(idx:stat().maintenance.rebuilds,
                                rebuilds + 1)
                t.assert_equals(idx:stat().maintenance.running, false)
            end)
            t.assert_equals(idx:stat().slots.reusable, 0)
            t.assert_equals(idx:stat().slots.nodes, size - threshold)
        end
    end)
end

g.test_drop_before_scheduled_rebuild = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local fiber = require('fiber')
        local e = require('experimental.embedding').new
        local s = box.schema.space.create('vector_tmp', {type = 'temporary'})
        s:create_index('pk')
        local idx = s:create_index('vec', {
            type = 'experimental.vector', dimension = 2,
        })
        for i = 1, 256 do
            s:insert{i, e({i, 0})}
            fiber.yield()
        end
        -- Temporary DML can schedule maintenance and drop the space
        -- without yielding to the maintenance fiber.
        for i = 1, 64 do s:delete{i} end
        s:insert{257, e({257, 0})}
        fiber.yield()
        t.assert_equals(idx:stat().maintenance.rebuilds, 0)
        t.assert_equals(idx:stat().maintenance.running, false)
        t.assert_equals(idx:stat().slots.reusable, 63)
        s:delete{257}
        s:insert{258, e({258, 0})}
        -- Force the queued rebuild even though slot reuse lowered the garbage
        -- count below the automatic threshold.
        idx:compact()
        idx:compact()
        helper.wait_for_compaction(idx, 0)
        t.assert_equals(idx:stat().maintenance.rebuilds, 1)
        t.assert_equals(idx:stat().slots.reusable, 0)
        idx:compact()
        s:drop()
        fiber.yield()
        t.assert_equals(box.space.vector_tmp, nil)
    end)
end

g.test_mirrored_insert_failure_is_atomic = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local vector = embedding.new({1, 0})
        local idx = s.index.vec
        s:insert{1, vector}
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', true)
        local previous = helper.start_delayed_compaction(idx)
        local failures, successes = 0, 0
        for fail_at = 0, 60 do
            box.begin()
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', fail_at)
            local ok = pcall(s.replace, s, {1, embedding.new({2, 0})})
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
            box.rollback()
            if ok then successes = successes + 1
            else failures = failures + 1 end
            t.assert_equals(idx:vector_search(vector, {limit = 1})[1][2],
                            vector)
        end
        t.assert_gt(failures, 0)
        t.assert_gt(successes, 0)
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][2], vector)
        t.assert_equals(idx:stat().memory.transient, 0)
        helper.compact_and_wait(idx)
        t.assert_equals(idx:stat().slots.reusable, 0)
    end)
end

g.test_writes_after_rebuild_publication = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_lifecycle
        local idx = s.index.vec
        s:insert{1, embedding.new({1, 0})}
        local generation = idx:stat().hnsw.generation
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_GC_DELAY', true)
        local previous = idx:stat().maintenance.rebuilds
        idx:compact()
        t.helpers.retrying({}, function()
            t.assert_not_equals(idx:stat().hnsw.generation, generation)
        end)
        t.assert_equals(idx:stat().maintenance.running, true)
        local a, b = embedding.new({2, 0}), embedding.new({3, 0})
        s:replace{1, a, 'after publication'}
        s:insert{2, b}
        t.assert_equals(idx:vector_search(a, {limit = 1})[1][3],
                        'after publication')
        box.error.injection.set('ERRINJ_VECTOR_REBUILD_GC_DELAY', false)
        helper.wait_for_compaction(idx, previous)
        t.assert_equals(idx:stat().memory.transient, 0)
        t.assert_equals(idx:vector_search(b, {limit = 1})[1][1], 2)
        t.assert_equals(idx:vector_search(a, {limit = 1})[1][2], a)
    end)
end
