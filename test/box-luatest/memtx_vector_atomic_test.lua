local justrun = require('luatest.justrun')
local server = require('luatest.server')
local t = require('luatest')
local treegen = require('luatest.treegen')

local panic_group = t.group('memtx_vector_rollback_oom', {
    {mvcc = false},
    {mvcc = true},
    {mvcc = false, secondary = true},
})

panic_group.test_delete_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'main.lua', [[
        local mvcc = arg[1] == 'true'
        box.cfg{memtx_use_mvcc_engine = mvcc}
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, require('experimental.embedding').new({1, 0})}
        if arg[2] == 'true' then
            s:create_index('extra')
            -- Fail the TREE delete after VECTOR, then fail the reinsert.
            box.error.injection.set('ERRINJ_INDEX_OOM_COUNTDOWN', 1)
            box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
            s:delete{1}
            os.exit(0)
        end
        if mvcc then s:create_index('extra') end
        box.begin()
        s:delete{1}
        -- DDL discards the MVCC stories and forces a physical rollback.
        if mvcc then s.index.extra:drop() end
        box.error.injection.set('ERRINJ_VECTOR_ALLOC', 0)
        box.rollback()
        os.exit(0)
    ]])
    local args = {'main.lua', tostring(cg.params.mvcc),
                  tostring(cg.params.secondary)}
    local res = justrun.tarantool(dir, {}, args, {nojson = true, stderr = true})
    t.assert_equals(res.exit_code, 1, res.stderr)
    t.assert_str_contains(res.stderr, 'Failed to allocate')
    t.assert_str_contains(res.stderr, "failed to roll back index 'vec'")
end

local g = t.group('memtx_vector_atomic', {
    {mvcc = false},
    {mvcc = true},
})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {
        memtx_use_mvcc_engine = cg.params.mvcc,
    }})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_atomic')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'tag', type = 'string'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = {{2, 'embedding'}}})
        s:create_index('tag', {unique = true, parts = {{3, 'string'}}})
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.space.vector_atomic:drop()
    end)
end)

g.test_later_secondary_failure = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        s:insert{1, e({1, 0}), 'a'}
        s:insert{2, e({0, 1}), 'b'}
        local before = s.index.vec:stat()
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.replace, s, {1, e({0.5, 0.5}), 'b'})
        local after = s.index.vec:stat()
        -- The rejected insertion leaves a reusable slot in the graph.
        t.assert_equals(after.slots.nodes, before.slots.nodes + 1)
        t.assert_equals(after.slots.embeddings, before.slots.embeddings)
        t.assert_equals(after.slots.reusable, before.slots.reusable + 1)
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'a'})
        local found = s.index.vec:vector_search(e({1, 0}), {limit = 3})
        t.assert_equals(found, {s:get{1}, s:get{2}})
        s:replace{1, e({0.9, 0.1}), 'c'}
        t.assert_equals(s:get{1}:totable(), {1, e({0.9, 0.1}), 'c'})
    end)
end

g.test_later_functional_index_error = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        box.schema.func.create('check_tag', {
            body = [[function(tuple)
                if rawget(_G, 'reject_tag') then
                    require('fiber').set_slice(0)
                    error('invalid tag')
                end
                return {tuple[3]}
            end]],
            is_deterministic = true,
        })
        local idx = s:create_index('by_tag', {func = 'check_tag',
                                              parts = {{1, 'string'}}})
        local old = {1, e({1, 0}), 'old'}
        s:insert(old)
        -- Restore the VECTOR node despite the writer's expired slice.
        local function check_rollback(method, ...)
            rawset(_G, 'reject_tag', true)
            local ok, err = pcall(method, s, ...)
            require('fiber').set_slice(1)
            rawset(_G, 'reject_tag', nil)
            t.assert_not(ok)
            t.assert_equals(err.code, box.error.FUNC_INDEX_FUNC)
            t.assert_str_contains(err.prev.message, 'invalid tag')
            t.assert_equals(s.index.tag:get{'old'}:totable(), old)
            t.assert_equals(s.index.vec:vector_search(old[2], {limit = 2}),
                            {old})
        end
        check_rollback(s.update, {1}, {{'=', 3, 'new'}})
        check_rollback(s.replace, {1, e({0, 1}), 'new'})
        -- MVCC defers physical deletion until story GC.
        if not box.cfg.memtx_use_mvcc_engine then
            check_rollback(s.delete, {1})
        end
        idx:drop()
        box.schema.func.drop('check_tag')
    end)
end

g.test_transaction_and_savepoint_rollback = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local expected = {1, e({1, 0}), 'a'}
        s:insert(expected)
        s:insert{2, e({1, 1}), 'c'}
        for _, use_savepoint in ipairs({false, true}) do
            box.begin()
            local savepoint = use_savepoint and box.savepoint()
            s:replace{1, e({0, 1}), 'b'}
            if savepoint then
                box.rollback_to_savepoint(savepoint)
                box.commit()
            else
                box.rollback()
            end
            t.assert_equals(s:get{1}:totable(), expected)
            local found = s.index.vec:vector_search(expected[2], {limit = 1})
            t.assert_equals(found, {expected})
        end
    end)
end

g.test_invalid_replace_and_followup = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        s:insert{1, e({1, 0}), 'a'}
        t.assert_error_covers({
            type = 'IllegalParams',
            message = 'VECTOR index expects 2 coordinates, got 1',
        }, s.replace, s, {1, e({1}), 'b'})
        t.assert_error_covers({
            type = 'IllegalParams',
            message = 'Cosine distance requires a finite, nonzero vector',
        }, s.replace, s, {1, e({0, 0}), 'b'})
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'a'})
        local rows = s.index.vec:vector_search(e({1, 0}), {limit = 1})
        t.assert_equals(rows[1][1], 1)
        s:replace{1, e({0, 1}), 'b'}
        t.assert_equals(s:get{1}:totable(), {1, e({0, 1}), 'b'})
    end)
end

g.test_primary_key_and_nonvector_update = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local idx = s.index.vec
        s:insert{1, e({1, 0}), 'a'}
        s:update({1}, {{'=', 3, 'b'}})
        t.assert_equals(idx:vector_search(e({1, 0}), {limit = 1})[1]:totable(),
                        {1, e({1, 0}), 'b'})
        t.assert_equals(pcall(function()
            s:update({1}, {{'=', 1, 2}})
        end), false)
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'b'})
        box.begin()
        s:delete{1}
        s:insert{2, e({1, 0}), 'b'}
        box.commit()
        t.assert_equals(s:get{1}, nil)
        t.assert_equals(idx:vector_search(e({1, 0}), {limit = 1})[1]:totable(),
                        {2, e({1, 0}), 'b'})
        s:replace{2, e({0, 1}), 'c'}
        t.assert_equals(idx:vector_search(e({0, 1}), {limit = 1})[1][1], 2)
    end)
end

g.test_wal_failure_restores_vector = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        s:insert{1, e({1, 0}), 'a'}
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        local ok, err = pcall(s.replace, s, {1, e({0, 1}), 'b'})
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.WAL_IO)
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'a'})
        local rows = s.index.vec:vector_search(e({1, 0}), {limit = 1})
        t.assert_equals(rows[1][1], 1)
        s:replace{1, e({0, 1}), 'b'}
        t.assert_equals(s:get{1}:totable(), {1, e({0, 1}), 'b'})
    end)
end

g.test_repeated_replacement_and_delete_rollback = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local idx = s.index.vec
        s:insert{1, e({1, 0}), 'a'}
        for i = 1, 48 do
            local vector = e({1 / (i + 1), 1})
            s:replace{1, vector, 'a'}
            local found = idx:vector_search(vector, {limit = 1})
            t.assert_equals({#found, found[1][1]}, {1, 1})
        end
        box.begin()
        s:delete{1}
        box.rollback()
        t.assert_equals(s:get{1}[1], 1)
        t.assert_equals(idx:vector_search(e({0, 1}), {limit = 1})[1][1], 1)
        s:delete{1}
        t.assert_equals(#idx:vector_search(e({0, 1}), {limit = 1}), 0)
        s:insert{1, e({1, 0}), 'a'}
        t.assert_equals(idx:vector_search(e({1, 0}), {limit = 1})[1][1], 1)
    end)
end

g.test_vector_allocation_failures = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local errinj = box.error.injection
        -- Reject the VECTOR key after TREE inserts the tuple. The injected
        -- TREE failure must stay disabled while undoing the primary insert.
        errinj.set('ERRINJ_INDEX_OOM_COUNTDOWN', 1)
        local inserted, insert_err = pcall(s.insert, s, {1, e({1}), 'a'})
        errinj.set('ERRINJ_INDEX_OOM', false)
        errinj.set('ERRINJ_INDEX_OOM_COUNTDOWN', -1)
        t.assert_not(inserted)
        t.assert_equals(insert_err.type, 'IllegalParams')
        t.assert_equals(s:get{1}, nil)
        s:insert{1, e({1, 0}), 'a'}
        local succeeded = false
        for countdown = 0, 48 do
            box.begin()
            errinj.set('ERRINJ_VECTOR_ALLOC', countdown)
            local ok, err = pcall(s.replace, s, {1, e({0, 1}), 'b'})
            -- A physical rollback may need to insert the old embedding.
            local reinsert = ok and not box.cfg.memtx_use_mvcc_engine
            local fail_at = reinsert and -1 or 0
            errinj.set('ERRINJ_VECTOR_ALLOC', fail_at)
            box.rollback()
            local remaining = errinj.get('ERRINJ_VECTOR_ALLOC')
            errinj.set('ERRINJ_VECTOR_ALLOC', -1)
            t.assert_equals(remaining, fail_at)
            t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'a'})
            local found = s.index.vec:vector_search(e({1, 0}), {limit = 1})
            t.assert_equals(found[1][1], 1)
            if ok then
                t.assert_gt(countdown, 0)
                succeeded = true
                break
            end
            t.assert_equals(err.type, 'OutOfMemory')
        end
        t.assert(succeeded)
        s:replace{1, e({0, 1}), 'b'}
        t.assert_equals(s:get{1}:totable(), {1, e({0, 1}), 'b'})
    end)
end

g.test_later_index_rejects_replace = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        s:insert{1, e({1, 0}), 'a'}
        s:insert{2, e({0, 1}), 'b'}
        local before = s.index.vec:bsize()
        -- Reject both a shared embedding and a newly inserted graph node.
        for _, vector in ipairs({{1, 0}, {1, 1}}) do
            t.assert_error_covers({name = 'TUPLE_FOUND', index = 'tag'},
                                  s.replace, s, {1, e(vector), 'b'})
            if vector[2] == 0 then
                t.assert_equals(s.index.vec:bsize(), before)
            end
            local rows, _, distances = s.index.vec:vector_search(e({1, 0}), {
                limit = 2, with_distance = true,
            })
            t.assert_equals(rows, {s:get{1}, s:get{2}})
            t.assert_equals(distances, {0, 1})
            t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'a'})
        end
        s:replace{1, e({1, 1}), 'c'}
        t.assert_equals(s:get{1}:totable(), {1, e({1, 1}), 'c'})
    end)
end

g.test_shared_embedding_version_lifetime = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        s:insert{1, e({1, 0}), 'a'}
        local before = s.index.vec:bsize()
        box.begin()
        s:update({1}, {{'=', 3, 'b'}})
        local savepoint = box.savepoint()
        s:update({1}, {{'=', 3, 'c'}})
        -- Payload-only versions belong to memtx history.
        t.assert_equals(s.index.vec:bsize(), before)
        box.rollback_to_savepoint(savepoint)
        local rows = s.index.vec:vector_search(e({1, 0}), {limit = 1})
        t.assert_equals(rows[1][3], 'b')
        box.commit()
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(s.index.vec:bsize(), before)
        t.assert_equals(s:get{1}:totable(), {1, e({1, 0}), 'b'})
    end)
end

g.test_ddl_releases_aborted_bindings = function(cg)
    t.skip_if(not cg.params.mvcc, 'DDL invalidates concurrent MVCC writers')
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_atomic
        local function insert_and_invalidate()
            s:create_index('extra')
            box.begin()
            s:insert{1, e({1, 0}), 'a'}
            local ddl = fiber.new(function() s.index.extra:drop() end)
            ddl:set_joinable(true)
            local ok, err = ddl:join()
            box.rollback()
            t.assert(ok, tostring(err))
            t.assert_equals(s:get{1}, nil)
            return s.index.vec:bsize()
        end

        local initial = insert_and_invalidate()
        t.assert_equals(insert_and_invalidate(), initial)
    end)
end

g.test_range_delete_decisions = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local second = s:create_index('vec2', {type = 'experimental.vector'})
        for i = 1, 3 do
            s:insert{i, e({1, i}), tostring(i)}
        end
        local size = s.index.vec:bsize()
        local size2 = second:bsize()
        box.begin()
        s:delete_range(1, 4)
        box.rollback()
        box.internal.memtx_tx_gc(1000)
        t.assert_equals(s.index.vec:bsize(), size)
        t.assert_equals(second:bsize(), size2)
        t.assert_equals(s:count(), 3)
        s:delete_range(1, 4)
        box.internal.memtx_tx_gc(1000)
        t.assert_lt(s.index.vec:bsize(), size)
        t.assert_lt(second:bsize(), size2)
        t.assert_equals(s:count(), 0)
    end)
end

g.test_dml_and_ddl_in_one_transaction = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_atomic
        local first, second = e({1, 0}), e({0, 1})
        s:insert{1, first, 'a'}
        local function change_and_drop(commit)
            local old_tag = s:get{1}[3]
            local new_tag = old_tag == 'a' and 'changed' or 'a'
            s:create_index('extra', {if_not_exists = true})
            box.begin()
            s:replace{1, first, 'copy'}
            s:replace{1, second, 'b'}
            s:insert{2, first, 'temp'}
            s:delete{2}
            s:replace{1, first, new_tag}
            s.index.extra:drop()
            if commit then
                box.commit()
            else
                box.rollback()
            end
            t.assert_equals(s.index.extra == nil, commit)
            t.assert_equals(s:get{1}:totable(),
                            {1, first, commit and new_tag or old_tag})
            t.assert_equals(s:get{2}, nil)
            t.assert_equals(s.index.vec:vector_search(first, {limit = 2}),
                            {s:get{1}})
            return s.index.vec:bsize()
        end
        for _, commit in ipairs({false, true}) do
            local size = change_and_drop(commit)
            t.assert_equals(change_and_drop(commit), size)
        end
    end)
end

g.test_ddl_with_prepared_blind_replace = function(cg)
    t.skip_if(not cg.params.mvcc, 'concurrent writers require MVCC')
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local fiber = require('fiber')
        local s = box.space.vector_atomic
        local function write_and_drop()
            s:create_index('extra')
            -- The prepared replace will delete the other writer's tuple.
            box.begin()
            s:replace{1, e({0, 1}), 'last'}
            local writer = fiber.new(function()
                s:replace{1, e({1, 0}), 'first'}
            end)
            writer:set_joinable(true)
            local ok, err = writer:join()
            t.assert(ok, tostring(err))

            local ddl
            box.error.injection.set('ERRINJ_WAL_DELAY', true)
            ok, err = pcall(function()
                box.commit({wait = 'submit'})
                ddl = fiber.new(function() s.index.extra:drop() end)
                ddl:set_joinable(true)
                t.helpers.retrying({}, function()
                    t.assert_equals(s.index.extra, nil)
                end)
            end)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
            t.assert(ok, tostring(err))
            ok, err = ddl:join()
            t.assert(ok, tostring(err))
            t.assert_equals(s:get{1}:totable(), {1, e({0, 1}), 'last'})
            t.assert_equals(s.index.vec:vector_search(e({0, 1}), {limit = 2}),
                            {s:get{1}})
            return s.index.vec:bsize()
        end
        local size = write_and_drop()
        t.assert_equals(write_and_drop(), size)
    end)
end
