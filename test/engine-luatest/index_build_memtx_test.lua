local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_memtx', {{mvcc = false}, {mvcc = true}})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.rollback()
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
            box.error.injection.set('ERRINJ_WAL_WRITE', false)
            box.error.injection.set('ERRINJ_WAL_DELAY', false)
            box.error.injection.set('ERRINJ_INDEX_OOM', false)
            box.error.injection.set('ERRINJ_INDEX_OOM_COUNTDOWN', -1)
        end
        for _, name in ipairs({'test', 'other'}) do
            if box.space[name] then box.space[name]:drop() end
        end
        if box.func.build_key then box.func.build_key:drop() end
        rawset(_G, 'index_build_calls', nil)
    end)
end)

local function test_delete_range(cg, mode)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function(mode)
        local fiber = require('fiber')
        -- Each range is entirely before, entirely after, or across cursor 10.
        for _, range in ipairs({{1, 4}, {15, 18}, {8, 13}}) do
            local s = box.schema.space.create('test')
            s:create_index('pk')
            for i = 1, 30 do s:insert{i, i * 10} end
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
            local builder = fiber.new(function()
                s:create_index('sk', {parts = {{2, 'unsigned'}}})
            end)
            builder:set_joinable(true)
            t.helpers.retrying({}, function()
                local cursor = box.space._index_local:get{s.id, 1}
                t.assert_not_equals(cursor, nil)
                t.assert_equals(cursor[3], {10})
            end)

            -- An empty range has no engine savepoint.
            s:delete_range({31}, {32})
            local before = s:select{}
            box.begin()
            local savepoint = box.savepoint()
            if mode == 'statement' then
                local function fail()
                    error('delete range rollback')
                end
                s:on_replace(fail)
                t.assert_error_msg_contains('delete range rollback',
                    s.delete_range, s, {range[1]}, {range[2]})
                s:on_replace(nil, fail)
            else
                s:delete_range({range[1]}, {range[2]})
            end
            if mode == 'rollback' then
                box.rollback()
            elseif mode == 'savepoint' then
                box.rollback_to_savepoint(savepoint)
                box.commit()
            elseif mode == 'wal' then
                box.error.injection.set('ERRINJ_WAL_WRITE', true)
                t.assert_error_covers({code = box.error.WAL_IO}, box.commit)
                box.error.injection.set('ERRINJ_WAL_WRITE', false)
            else
                box.commit()
            end
            if mode == 'commit' then
                t.assert_equals(s:len(), 30 - range[2] + range[1])
            else
                t.assert_equals(s:select{}, before)
            end

            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
            local ok, err = builder:join(10)
            t.assert(ok, tostring(err))
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
            t.assert_equals(s.index.sk:select{}, s:select{})
            s:drop()
        end
    end, {mode})
end

g.test_delete_range_commit = function(cg)
    test_delete_range(cg, 'commit')
end

g.test_delete_range_rollback = function(cg)
    test_delete_range(cg, 'rollback')
end

g.test_delete_range_savepoint = function(cg)
    test_delete_range(cg, 'savepoint')
end

g.test_delete_range_statement = function(cg)
    test_delete_range(cg, 'statement')
end

g.test_delete_range_wal_failure = function(cg)
    test_delete_range(cg, 'wal')
end

g.test_empty_space_transaction = function(cg)
    cg.server:exec(function()
        for _, pk_type in ipairs({'tree', 'hash'}) do
            for _, commit in ipairs({false, true}) do
                box.begin()
                local s = box.schema.space.create('test')
                s:create_index('pk', {type = pk_type})
                s:create_index('sk', {parts = {{2, 'unsigned'}}})
                s:insert{1, 10}
                if commit then
                    box.commit()
                    t.assert_equals(s.index.sk:get{10}, {1, 10})
                    s:drop()
                else
                    box.rollback()
                    t.assert_equals(box.space.test, nil)
                end
            end
        end
    end)
end

g.test_empty_index_after_dml = function(cg)
    cg.server:exec(function()
        local other = box.schema.space.create('other')
        other:create_index('pk')
        for _, pk_type in ipairs({'tree', 'hash'}) do
            for _, commit in ipairs({false, true}) do
                local s = box.schema.space.create('test')
                s:create_index('pk', {type = pk_type})
                box.begin()
                other:replace{1}
                s:create_index('sk', {parts = {{2, 'unsigned'}}})
                if commit then
                    box.commit()
                    s:insert{1, 10}
                    t.assert_equals(s.index.sk:get{10}, {1, 10})
                else
                    box.rollback()
                    t.assert_equals(s.index.sk, nil)
                end
                s:drop()
            end
        end
    end)
end

g.test_empty_index_after_delete = function(cg)
    cg.server:exec(function()
        for _, commit in ipairs({false, true}) do
            local s = box.schema.space.create('test')
            s:create_index('pk')
            s:insert{1, 10}
            box.begin()
            s:delete{1}
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
            s:insert{2, 20}
            if commit then
                box.commit()
                t.assert_equals(s.index.sk:select{}, {{2, 20}})
            else
                box.rollback()
                t.assert_equals(s.index.sk, nil)
                t.assert_equals(s:select{}, {{1, 10}})
            end
            s:drop()
        end
    end)
end

g.test_nonempty_index_transaction = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        s:create_index('pk')
        box.begin()
        s:insert{1, 10}
        t.assert_error_covers({code = box.error.MULTISTATEMENT_TRANSACTION},
            function() s:create_index('sk', {parts = {{2, 'unsigned'}}}) end)
        box.rollback()
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(s:select{}, {})
    end)
end

-- Uncommitted inserts are absent from memtx's committed tuple statistics.
g.test_empty_space_prepared_insert = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test')
        s:create_index('pk')
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() s:insert{1, 10} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local tuple = s:get{1}
            box.commit()
            t.assert_equals(tuple, {1, 10})
        end)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        local ok, err = builder:join()
        t.assert(ok, tostring(err))
        t.assert_equals(s.index.sk:select{}, {{1, 10}})
    end)
end

g.test_empty_space_prepared_delete_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:insert{1, 10}
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() s:delete{1} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local tuple = s:get{1}
            box.commit()
            t.assert_equals(tuple, nil)
        end)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local writer_ok, writer_err = writer:join()
        local builder_ok, builder_err = builder:join()
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_not(writer_ok)
        t.assert_equals(writer_err.code, box.error.WAL_IO)
        t.assert_equals(s:select{}, {{1, 10}})
        if builder_ok then
            t.assert_equals(s.index.sk:select{}, {{1, 10}})
        else
            t.assert(builder_err.code == box.error.WAL_IO or
                     builder_err.code == box.error.CASCADE_ROLLBACK)
            t.assert_equals(s.index.sk, nil)
        end
    end)
end

g.test_function_evaluated_once = function(cg)
    cg.server:exec(function()
        box.schema.func.create('build_key', {
            is_deterministic = true,
            body = [[function(tuple)
                rawset(_G, 'index_build_calls', _G.index_build_calls + 1)
                return {tuple[2]}
            end]],
        })
        for _, pk_type in ipairs({'tree', 'hash'}) do
            local s = box.schema.space.create('test')
            s:create_index('pk', {type = pk_type})
            for i = 1, 30 do s:insert{i, i * 10} end
            rawset(_G, 'index_build_calls', 0)
            s:create_index('sk', {
                func = 'build_key', parts = {{1, 'unsigned'}},
            })
            t.assert_equals(_G.index_build_calls, 30)
            local expected = s:select{}
            table.sort(expected, function(a, b) return a[1] < b[1] end)
            t.assert_equals(s.index.sk:select{}, expected)
            s:drop()
        end
    end)
end

g.test_concurrent_function_evaluated_once = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        box.schema.func.create('build_key', {
            is_deterministic = true,
            body = [[function(tuple)
                rawset(_G, 'index_build_calls', _G.index_build_calls + 1)
                return {tuple[2]}
            end]],
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        rawset(_G, 'index_build_calls', 0)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {
                func = 'build_key', parts = {{1, 'unsigned'}},
            })
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert_not_equals(cursor, nil)
            t.assert_equals(cursor[3], {10})
        end)
        local calls = {_G.index_build_calls}
        s:replace{1, 1000}
        table.insert(calls, _G.index_build_calls)
        box.begin()
        s:replace{1, 2000}
        local savepoint = box.savepoint()
        s:replace{1, 3000}
        box.rollback_to_savepoint(savepoint)
        box.commit()
        table.insert(calls, _G.index_build_calls)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert(ok, tostring(err))
        table.insert(calls, _G.index_build_calls)
        t.assert_equals(calls, {10, 12, 16, 36})
        t.assert_equals(s.index.sk:get{2000}, {1, 2000})
        t.assert_equals(s.index.sk:get{3000}, nil)
    end)
end

g.test_function_multikey_duplicates = function(cg)
    cg.server:exec(function()
        box.schema.func.create('build_key', {
            is_deterministic = true, opts = {is_multikey = true},
            body = [[function(tuple) return tuple[2] end]],
        })
        for _, unique in ipairs({false, true}) do
            local s = box.schema.space.create('test')
            s:create_index('pk')
            s:insert{1, {{'c'}, {'B'}, {'a'}, {'A'}, {box.NULL}, {'b'}}}
            s:create_index('sk', {
                func = 'build_key', unique = unique,
                parts = {{1, 'string', collation = 'unicode_ci',
                          is_nullable = true, exclude_null = true}},
            })
            t.assert_equals(s.index.sk:len(), 3)
            for _, key in ipairs({'a', 'b', 'c'}) do
                t.assert_equals(s.index.sk:select{key}, {s:get{1}})
            end
            s:drop()
        end
    end)
end

g.test_function_multikey_large_fanout = function(cg)
    cg.server:exec(function()
        require('fiber').set_max_slice(30)
        box.schema.func.create('build_key', {
            is_deterministic = true, opts = {is_multikey = true},
            body = [[function(tuple)
                local keys = {}
                for i = tuple[2], 1, -1 do
                    keys[#keys + 1] = {i}
                    keys[#keys + 1] = {i}
                end
                return keys
            end]],
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:insert{1, 4096}
        s:create_index('sk', {
            func = 'build_key', unique = false, parts = {{1, 'unsigned'}},
        })
        t.assert_equals(s.index.sk:len(), 4096)
        for _, i in ipairs({1, 2048, 4096}) do
            t.assert_equals(s.index.sk:select{i}, {{1, 4096}})
        end
    end)
end

g.test_function_multikey_overlap_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        box.schema.func.create('build_key', {
            is_deterministic = true, opts = {is_multikey = true},
            body = [[function(tuple) return tuple[2] end]],
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, {{i * 10}, {i * 10 + 1}}} end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {
                func = 'build_key', parts = {{1, 'unsigned'}},
            })
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert_not_equals(cursor, nil)
            t.assert_equals(cursor[3], {10})
        end)
        s:replace{1, {{12}, {11}, {12}}}
        box.begin()
        s:replace{1, {{13}, {11}, {13}}}
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        t.assert_error_covers({code = box.error.WAL_IO}, box.commit)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        box.begin()
        local savepoint = box.savepoint()
        s:replace{1, {{14}, {12}, {14}}}
        box.rollback_to_savepoint(savepoint)
        box.commit()
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert(ok, tostring(err))
        t.assert_equals(s.index.sk:len(), 60)
        for _, key in ipairs({11, 12}) do
            t.assert_equals(s.index.sk:get{key}, {1, {{12}, {11}, {12}}})
        end
        for _, key in ipairs({10, 13, 14}) do
            t.assert_equals(s.index.sk:get{key}, nil)
        end
    end)
end

g.test_function_multikey_partial_prepare = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        box.schema.func.create('build_key', {
            is_deterministic = true, opts = {is_multikey = true},
            body = [[function(tuple) return tuple[2] end]],
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 30 do
            s:insert{i, {{i * 100}, {i * 100 + 1}, {i * 100 + 2}}}
        end
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {
                func = 'build_key', parts = {{1, 'unsigned'}},
            })
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert_not_equals(cursor, nil)
            t.assert_equals(cursor[3], {10})
        end)
        local original = s:get{1}
        -- Fail each insert and delete of the hidden functional index.
        -- Deleting old key 100 is a no-op, followed by real deletions.
        for countdown = 0, 5 do
            box.begin()
            s:replace{1, {{100}, {103}, {104}}}
            errinj.set('ERRINJ_INDEX_OOM_COUNTDOWN', countdown)
            t.assert_error_covers({type = 'OutOfMemory'}, box.commit)
            errinj.set('ERRINJ_INDEX_OOM', false)
            errinj.set('ERRINJ_INDEX_OOM_COUNTDOWN', -1)
            t.assert_equals(s:get{1}, original)
        end
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join(10)
        t.assert(ok, tostring(err))
        t.assert_equals(s.index.sk:len(), 90)
        for _, key in ipairs({100, 101, 102}) do
            t.assert_equals(s.index.sk:get{key}, original)
        end
        for _, key in ipairs({103, 104}) do
            t.assert_equals(s.index.sk:get{key}, nil)
        end
    end)
end

g.test_function_multikey_old_side_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        box.schema.func.create('build_key', {
            is_deterministic = true, opts = {is_multikey = true},
            body = [[function(tuple) return tuple[2] end]],
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, {{i * 10}, {i * 10 + 1}}} end
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {
                func = 'build_key', parts = {{1, 'unsigned'}},
            })
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert_not_equals(cursor, nil)
            t.assert_equals(cursor[3], {10})
        end)
        local original = s:get{1}
        box.begin()
        -- Only the deletion is behind the cursor. Rollback must restore
        -- its keys and release the unapplied insertion's captured keys.
        s:delete{1}
        s:insert{31, {{12}, {13}}}
        errinj.set('ERRINJ_WAL_WRITE', true)
        t.assert_error_covers({code = box.error.WAL_IO}, box.commit)
        errinj.set('ERRINJ_WAL_WRITE', false)
        t.assert_equals(s:get{1}, original)
        t.assert_equals(s:get{31}, nil)
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join(10)
        t.assert(ok, tostring(err))
        t.assert_equals(s.index.sk:len(), 60)
        for _, key in ipairs({10, 11}) do
            t.assert_equals(s.index.sk:get{key}, original)
        end
        for _, key in ipairs({12, 13}) do
            t.assert_equals(s.index.sk:get{key}, nil)
        end
    end)
end
