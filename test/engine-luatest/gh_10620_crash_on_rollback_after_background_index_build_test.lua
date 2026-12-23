local server = require('luatest.server')
local t = require('luatest')

local g = t.group(nil, {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_each(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

g.test_crash_on_wal_failure = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local space = box.schema.space.create('test', {engine = engine})
        space:create_index('pk')
        for i = 1, 100 do
            space:replace({i, i})
        end
        local ch = fiber.channel(1)
        fiber.create(function()
            box.begin()
            space:create_index('sk')
            ch:put(true)
            box.error.injection.set('ERRINJ_WAL_DELAY', true)
            box.commit()
        end)
        fiber.create(function()
            box.begin()
            for i = 1, 100 do
                space:replace{i, i}
            end
            ch:put(true)
            box.commit()
        end)
        ch:get()
        ch:get()
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
    end, {cg.params.engine})
end

-- Cover the case with manual rollback. Bump the space cache version
-- in order to check that implementation doesn't rely on it.
g.test_manual_rollback = function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local space = box.schema.space.create('test', {engine = engine})
        space:create_index('pk')
        for i = 1, 100 do
            space:replace({i, i})
        end
        local select_result = space:select{}
        local ddl = fiber.create(function()
            box.begin()
            space:create_index('sk')
            box.commit()
        end)
        ddl:set_joinable(true)
        fiber.create(function()
            box.begin()
            for i = 1, 100 do
                space:replace{i, i + 100}
            end
            -- Bump space cache version
            box.schema.space.create('test2')
            box.rollback()
        end)
        local ok, err = ddl:join()
        t.assert(ok, err)
        t.assert_equals(space.index.sk:select{}, select_result)
    end, {cg.params.engine})
end

-- A delete ahead of the cursor can make a prepared batch skip a tuple.
-- Rolling back the delete must also roll back that batch, so the build cannot
-- publish an index with a missing tuple.
g.test_delete_ahead_of_cursor_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.engine ~= 'memtx', 'bitset and rtree are memtx only')
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        for _, type in ipairs({'bitset', 'rtree'}) do
            local s = box.schema.space.create('test')
            s:create_index('pk')
            local function tuple(i)
                return {i, type == 'bitset' and i % 7 or {i % 7, i % 5}}
            end
            for i = 1, 30 do
                s:replace(tuple(i))
            end
            local parts = type == 'bitset' and {{2, 'unsigned'}} or
                          {{2, 'array'}}
            local opts = {type = type, parts = parts, unique = false}
            errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
            local builder = fiber.create(function()
                t.assert_error_covers({code = box.error.CASCADE_ROLLBACK},
                                      s.create_index, s, 'sk', opts)
            end)
            builder:set_joinable(true)
            -- Confirm the first batch before blocking the source writer.
            box.ctl.wal_sync()
            t.assert_equals(box.space._index_local:get{s.id, 1}[3], {10})

            -- The countdown parks this WAL message before the dependent
            -- batch is submitted, so only the source gets WAL_IO.
            errinj.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
            local deleter = fiber.create(function()
                t.assert_error_covers({code = box.error.WAL_IO},
                                      s.delete, s, {11})
                errinj.set('ERRINJ_WAL_WRITE', false)
            end)
            deleter:set_joinable(true)
            t.helpers.retrying({}, function()
                t.assert(errinj.get('ERRINJ_WAL_DELAY'))
            end)
            errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
            t.helpers.retrying({}, function()
                -- The prepared cursor proves that the batch passed key 11
                -- while its deletion was still waiting for WAL.
                t.assert_equals(box.space._index_local:get{s.id, 1}[3], {21})
            end)
            errinj.set('ERRINJ_WAL_WRITE', true)
            errinj.set('ERRINJ_WAL_DELAY', false)
            t.assert(deleter:join())
            t.assert(builder:join())

            t.assert_equals(s:get{11}, tuple(11))
            t.assert_equals(s:count(), 30)
            t.assert_equals(s.index.sk, nil)
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
            -- Deleting the restored tuple and rebuilding must not leave
            -- either a stale entry or a missing unrelated tuple.
            s:delete{11}
            s:create_index('sk', opts)
            local rows = s.index.sk:select{}
            table.sort(rows, function(a, b) return a[1] < b[1] end)
            t.assert_equals(rows, s:select{})
            t.assert_equals(s:count(), 29)
            s:drop()
        end
    end)
end

-- gh-13487: deleting a missing tuple from a large bitset index used to remove
-- its first tuple. A rolled-back batch can no longer leave that hole. Exercise
-- delete rollback in the same large hidden index and check all surviving rows.
g.test_large_bitset_delete_rollback_keeps_others = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.engine ~= 'memtx', 'bitset is memtx only')
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        fiber.self():set_max_slice(60)
        local s = box.schema.space.create('test')
        s:create_index('pk')
        box.begin()
        for i = 1, 150000 do
            s:replace{i, i % 7}
        end
        box.commit()
        local function pause_build(_, new)
            if new ~= nil and new[1] == s.id and new[3][1] == 100000 then
                errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
            end
        end
        box.space._index_local:on_replace(pause_build)
        local builder = fiber.create(function()
            s:create_index('sk', {type = 'bitset', parts = {{2, 'unsigned'}},
                                  unique = false})
        end)
        builder:set_joinable(true)
        t.helpers.retrying({timeout = 60}, function()
            local marker = box.space._index_local:get{s.id, 1}
            t.assert(marker)
            t.assert_equals(marker[3], {100000})
        end)
        box.ctl.wal_sync()
        box.space._index_local:on_replace(nil, pause_build)

        -- Keep the builder paused while the already copied tuple is deleted
        -- and restored. Its large bitset is retained throughout the rollback.
        errinj.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
        local deleter = fiber.create(function()
            t.assert_error_covers({code = box.error.WAL_IO},
                                  s.delete, s, {100000})
            errinj.set('ERRINJ_WAL_WRITE', false)
        end)
        deleter:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(errinj.get('ERRINJ_WAL_DELAY'))
        end)
        errinj.set('ERRINJ_WAL_WRITE', true)
        errinj.set('ERRINJ_WAL_DELAY', false)
        t.assert(deleter:join())
        t.assert_equals(s:get{100000}, {100000, 100000 % 7})
        t.assert_equals(box.space._index_local:get{s.id, 1}[3], {100000})
        t.assert_equals(s:delete{100000}, {100000, 100000 % 7})

        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local ok, err = builder:join()
        t.assert(ok, err)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
        t.assert_equals(#rows, 149999)
        local found = false
        for _, tuple in s.index.sk:pairs({1}, {iterator = 'BITS_ALL_SET'}) do
            if tuple[1] == 1 then
                found = true
                break
            end
        end
        t.assert(found)
        s:drop()
    end)
end

-- A replace can remove a copied key while the next batch inserts another
-- tuple with that key. Source rollback must undo the dependent batch before
-- restoring the original key, without losing either source tuple.
g.test_rollback_of_excluded_key_replace = function(cg)
    t.tarantool.skip_if_not_debug()
    t.skip_if(cg.params.engine ~= 'memtx', 'tests Memtx build rollback')
    cg.server:exec(function()
        local fiber = require('fiber')
        local errinj = box.error.injection
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:replace{1, 10}
        for i = 2, 30 do
            s:replace{i, i == 11 and 10 or 1000 + i}
        end
        local expected = s:select{}
        local opts = {parts = {{2, 'unsigned', is_nullable = true,
                               exclude_null = true}}}
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local builder = fiber.create(function()
            t.assert_error_covers({code = box.error.CASCADE_ROLLBACK},
                                  s.create_index, s, 'sk', opts)
        end)
        builder:set_joinable(true)
        box.ctl.wal_sync()
        t.assert_equals(box.space._index_local:get{s.id, 1}[3], {10})

        errinj.set('ERRINJ_WAL_DELAY_COUNTDOWN', 0)
        local replacer = fiber.create(function()
            t.assert_error_covers({code = box.error.WAL_IO},
                                  s.replace, s, {1, box.NULL})
            errinj.set('ERRINJ_WAL_WRITE', false)
        end)
        replacer:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(errinj.get('ERRINJ_WAL_DELAY'))
        end)
        errinj.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            -- The batch has inserted {11, 10} into the hidden index while
            -- {1, 10} is still removed by the prepared replacement.
            t.assert_equals(box.space._index_local:get{s.id, 1}[3], {20})
        end)
        errinj.set('ERRINJ_WAL_WRITE', true)
        errinj.set('ERRINJ_WAL_DELAY', false)
        t.assert(replacer:join())
        t.assert(builder:join())

        t.assert_equals(s:select{}, expected)
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
                              s.create_index, s, 'sk', opts)
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        s:delete{11}
        s:create_index('sk', opts)
        t.assert_equals(s.index.sk:get{10}, {1, 10})
        t.assert_equals(s.index.sk:count(), 29)
    end)
end
