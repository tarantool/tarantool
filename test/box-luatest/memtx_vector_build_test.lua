local t = require('luatest')
local server = require('luatest.server')

local g = t.group(nil, {{mvcc = false}, {mvcc = true}})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
    cg.server:start()
    cg.server:exec(function()
        rawset(_G, 'build', function()
            return box.space.test:create_index('vec', {
                type = 'experimental.vector', distance = 'l2',
            })
        end)
        rawset(_G, 'start_build', function()
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
            local builder = require('fiber').create(_G.build)
            builder:set_joinable(true)
            return builder
        end)
        rawset(_G, 'check_graph', function()
            local s = box.space.test
            local rows = s.index.vec:select({{0, 0}}, {
                iterator = 'neighbor', limit = 32,
            })
            table.sort(rows, function(a, b) return a[1] < b[1] end)
            t.assert_equals(rows, s.index.pk:select())
        end)
    end)
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 10 do s:insert{i, e({i, 0})} end
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if t.tarantool.is_debug_build() then
            local inject = box.error.injection.set
            inject('ERRINJ_VECTOR_ALLOC', -1)
            inject('ERRINJ_WAL_WRITE', false)
            inject('ERRINJ_WAL_DELAY', false)
            inject('ERRINJ_BUILD_INDEX_DELAY', false)
            inject('ERRINJ_BUILD_INDEX_TIMEOUT', 0)
        end
        box.space.test:drop()
    end)
end)

g.test_invalid_tuple_aborts_build = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local e = require('experimental.embedding').new
        s:replace{10, e({1, 2, 3})}
        t.assert_error_covers({type = 'IllegalParams'}, _G.build)
        t.assert_equals(s.index.vec, nil)
        t.assert_equals(s:get{10}:totable(), {10, e({1, 2, 3})})
        s:replace{10, e({10, 0})}
        _G.build()
        _G.check_graph()
        s:truncate()
        _G.check_graph()
    end)
end

g.test_build_oom = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local inject = box.error.injection.set
        local builder = _G.start_build()
        inject('ERRINJ_VECTOR_ALLOC', 0)
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        inject('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_not(ok)
        t.assert_equals(err.type, 'OutOfMemory')
        t.assert_equals(box.space.test.index.vec, nil)
        t.assert_equals(box.space.test:count(), 10)
        _G.build()
        _G.check_graph()
    end)
end

g.test_first_mirror_error = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.mvcc, 'MVCC uses a read view while building')
    cg.server:exec(function()
        local s = box.space.test
        local e = require('experimental.embedding').new
        local builder = _G.start_build()
        -- Rollback and later writes must preserve the first mirror error.
        box.begin()
        s:insert{0, e({0, 0})}
        s:replace{1, e({1})}
        box.rollback()
        s:insert{0, e({0, 0})}
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert_not(ok)
        t.assert_equals(err.type, 'IllegalParams')
        t.assert_equals(s.index.vec, nil)
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0})})
        _G.build()
        _G.check_graph()
    end)
end

g.test_oom_restoring_deleted_tuple_aborts_build = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.mvcc, 'MVCC uses a read view while building')
    cg.server:exec(function()
        local inject = box.error.injection.set
        local s = box.space.test
        local builder = _G.start_build()
        box.begin()
        local row = s:delete{1}
        -- The builder already indexed this row and mirrored its deletion.
        inject('ERRINJ_VECTOR_ALLOC', 0)
        box.rollback()
        inject('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_equals(s:get{1}, row)
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert_not(ok)
        t.assert_equals(err.type, 'OutOfMemory')
        t.assert_equals(s.index.vec, nil)
        _G.build()
        _G.check_graph()
    end)
end

g.test_temporary_space_with_pending_writer = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local e = require('experimental.embedding').new
        local inject = box.error.injection.set
        local s = box.schema.space.create('tmp', {type = 'temporary'})
        s:create_index('pk')
        s:insert{1, e({1, 0})}
        for _, scenario in ipairs({'concurrent', 'noop', 'empty'}) do
            if scenario == 'empty' then s:truncate() end
            local noop = scenario ~= 'concurrent'
            local opts = {type = 'experimental.vector', distance = 'l2'}
            local builder
            if not noop then
                -- Let the writer start after the scan's first tuple.
                inject('ERRINJ_BUILD_INDEX_DELAY', true)
                builder = fiber.create(s.create_index, s, 'vec', opts)
                builder:set_joinable(true)
            end
            inject('ERRINJ_WAL_DELAY', true)
            local writer = fiber.create(function()
                box.begin()
                -- The write to the persistent space makes commit wait for WAL.
                box.space.test:replace{1, e({1, 0})}
                if noop then
                    s:delete{99}
                else
                    s:insert{2, e({2, 0})}
                end
                box.commit()
            end)
            writer:set_joinable(true)
            if noop then
                t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                                      s.create_index, s, 'vec', opts)
            else
                inject('ERRINJ_BUILD_INDEX_DELAY', false)
                local built, build_err = builder:join()
                t.assert_not(built)
                t.assert_equals(build_err.code, box.error.TRANSACTION_CONFLICT)
            end
            t.assert_equals(s.index.vec, nil)
            inject('ERRINJ_WAL_DELAY', false)
            local ok, err = writer:join()
            t.assert(ok, err)
            local vec = s:create_index('vec', opts)
            local search = {iterator = 'neighbor', limit = 2}
            local rows = vec:select({{2, 0}}, search)
            t.assert_equals(rows, s.index.pk:select({}, {iterator = 'REQ'}))
            vec:drop()
        end
        s:drop()
    end)
end

g.test_hash_primary = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local s = box.space.test
        s:truncate()
        s.index.pk:drop()
        s:create_index('pk', {type = 'hash'})
        local row = {1, require('experimental.embedding').new({1, 0})}
        s:insert(row)
        t.assert_error_covers({code = box.error.UNSUPPORTED}, _G.build)
        t.assert_equals(s.index.vec, nil)
        s:truncate()
        _G.build()
        s:insert(row)
        helper.compact_and_wait(s.index.vec)
        _G.check_graph()
    end)
end

g.test_cancel_then_retry = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local builder = _G.start_build()
        builder:cancel()
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert_not(ok)
        t.assert_equals(err.type, 'FiberIsCancelled')
        t.assert_equals(box.space.test.index.vec, nil)
        _G.build()
        _G.check_graph()
    end)
end

g.test_alter_with_concurrent_dml = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function(mvcc)
        local fiber = require('fiber')
        local e = require('experimental.embedding').new
        local idx = _G.build()
        local inject = box.error.injection.set
        inject('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.create(idx.alter, idx, {distance = 'ip'})
        builder:set_joinable(true)
        -- Replace a tuple already indexed by the builder.
        box.space.test:replace{1, e({20, 0})}
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        if mvcc then
            t.assert_not(ok)
            t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
            t.assert_equals(idx:stat().config.distance, 'l2')
            idx:alter{distance = 'ip'}
        else
            t.assert(ok, err)
        end
        t.assert_equals(idx:stat().config.distance, 'ip')
        _G.check_graph()
    end, {cg.params.mvcc})
end

g.test_concurrent_dml = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function(mvcc)
        local e = require('experimental.embedding').new
        local s = box.space.test
        local builder = _G.start_build()
        -- The builder has indexed the first tuple and yielded.
        s:insert{0, e({0, 0})}
        for i = 1, 4 do s:replace{1, e({100 + i, 0})} end
        box.begin()
        s:replace{0, e({3, 0})}
        s:delete_range(0, 11)
        box.rollback()
        s:replace{10, e({200, 0})}
        s:delete_range(1, 3)
        s:insert{11, e({11, 0})}
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        if mvcc then
            t.assert_not(ok)
            t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
            t.assert_equals(s.index.vec, nil)
            _G.build()
        else
            t.assert(ok, err)
            local stat = s.index.vec:stat()
            t.assert_equals(stat.versions.retained, 0)
            t.assert_equals(stat.slots.embeddings, s:count())
        end
        _G.check_graph()
        t.assert_equals(s.index.vec:select({{200, 0}}, {
            iterator = 'neighbor', limit = 1,
        }), {{10, e({200, 0})}})
    end, {cg.params.mvcc})
end

local function test_older_prepared_writer(cg, fail)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.mvcc, 'The physical rollback guard is for non-MVCC')
    cg.server:exec(function(fail)
        local inject = box.error.injection.set
        local e = require('experimental.embedding').new
        local s = box.space.test
        inject('ERRINJ_WAL_DELAY', true)
        local writer = require('fiber').create(function()
            s:replace{1, e({100, 0})}
        end)
        writer:set_joinable(true)
        t.assert_equals(s:get{1}:totable(), {1, e({100, 0})})
        local builder = _G.start_build()
        inject('ERRINJ_WAL_WRITE', fail)
        inject('ERRINJ_WAL_DELAY', false)
        local written, write_err = writer:join()
        inject('ERRINJ_WAL_WRITE', false)
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        local built, build_err = builder:join()
        if fail then
            t.assert_not(written)
            t.assert_equals(write_err.code, box.error.WAL_IO)
            t.assert_not(built)
            t.assert_equals(build_err.code, box.error.TRANSACTION_CONFLICT)
            t.assert_equals(s.index.vec, nil)
            t.assert_equals(s:get{1}:totable(), {1, e({1, 0})})
            _G.build()
        else
            t.assert(written, write_err)
            t.assert(built, build_err)
            t.assert_equals(s.index.vec:select({{100, 0}}, {
                iterator = 'neighbor', limit = 1,
            }), {{1, e({100, 0})}})
        end
        _G.check_graph()
    end, {fail})
end

g.test_rollback_of_older_prepared_writer = function(cg)
    test_older_prepared_writer(cg, true)
end

g.test_commit_of_older_prepared_writer = function(cg)
    test_older_prepared_writer(cg, false)
end

g.test_writer_pending_at_publication = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.mvcc, 'MVCC uses a read view while building')
    cg.server:exec(function()
        local inject = box.error.injection.set
        local e = require('experimental.embedding').new
        local s = box.space.test
        -- ID 1 is already in the graph. ID 10 is ahead of the cursor.
        for _, id in ipairs({1, 10}) do
            for _, fail in ipairs({false, true}) do
                local old = s:get{id}
                local first = 100 * id + (fail and 20 or 0)
                local builder = _G.start_build()
                inject('ERRINJ_WAL_DELAY', true)
                local writer = require('fiber').create(function()
                    box.begin()
                    for i = 1, 4 do s:replace{id, e({first + i, 0})} end
                    box.commit()
                end)
                writer:set_joinable(true)
                inject('ERRINJ_BUILD_INDEX_DELAY', false)
                t.helpers.retrying({}, function() t.assert(s.index.vec) end)
                inject('ERRINJ_WAL_WRITE', fail)
                inject('ERRINJ_WAL_DELAY', false)
                local written, write_err = writer:join()
                local built, build_err = builder:join()
                inject('ERRINJ_WAL_WRITE', false)
                if fail then
                    t.assert_not(written)
                    t.assert_equals(write_err.code, box.error.WAL_IO)
                    t.assert_not(built)
                    t.assert_equals(build_err.code, box.error.CASCADE_ROLLBACK)
                    t.assert_equals(s:get{id}, old)
                    t.assert_equals(s.index.vec, nil)
                else
                    t.assert(written, write_err)
                    t.assert(built, build_err)
                    local row = {id, e({first + 4, 0})}
                    t.assert_equals(s.index.vec:select({row[2]}, {
                        iterator = 'neighbor', limit = 1,
                    }), {row})
                    local stat = s.index.vec:stat()
                    t.assert_equals(stat.versions.retained, 0)
                    t.assert_equals(stat.slots.embeddings, s:count())
                    _G.check_graph()
                    s.index.vec:drop()
                end
            end
        end
    end)
end

g.test_rollback_restores_unchecked_tuple = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.mvcc, 'MVCC uses a read view while building')
    cg.server:exec(function()
        local fiber = require('fiber')
        local inject = box.error.injection.set
        local s = box.space.test
        s:replace{2, 'invalid'}
        local builder = _G.start_build()
        inject('ERRINJ_WAL_DELAY', true)
        local writer = fiber.create(s.delete, s, {2})
        writer:set_joinable(true)
        -- Resume the scan at key 1. The delay exceeds the build time slice,
        -- so the builder yields after indexing the next surviving key, 3.
        inject('ERRINJ_BUILD_INDEX_TIMEOUT', 0.004)
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        builder:wakeup()
        fiber.yield()
        inject('ERRINJ_BUILD_INDEX_DELAY', true)
        inject('ERRINJ_BUILD_INDEX_TIMEOUT', 0)
        inject('ERRINJ_WAL_WRITE', true)
        inject('ERRINJ_WAL_DELAY', false)
        local written, write_err = writer:join()
        inject('ERRINJ_WAL_WRITE', false)
        inject('ERRINJ_BUILD_INDEX_DELAY', false)
        local built, build_err = builder:join()
        t.assert_not(written)
        t.assert_equals(write_err.code, box.error.WAL_IO)
        t.assert_not(built)
        t.assert_equals(build_err.code, box.error.FIELD_TYPE)
        t.assert_equals(s.index.vec, nil)
        t.assert_equals(s:get{2}:totable(), {2, 'invalid'})
    end)
end
