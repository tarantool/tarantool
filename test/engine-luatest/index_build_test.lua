local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build', t.helpers.matrix{
    engine = {'memtx', 'vinyl'}, mvcc = {false, true},
})

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        rawset(_G, 'index_build_test', {})
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        _G.index_build_test.start = function(opts)
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
            local f = fiber.new(function()
                return s:create_index('sk', opts or {parts = {{2, 'unsigned'}}})
            end)
            f:set_joinable(true)
            t.helpers.retrying({}, function()
                t.assert(box.space._index_local:get{s.id, 1})
            end)
            return f
        end
        _G.index_build_test.finish = function(f)
            box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
            local ok, err = f:join(10)
            t.assert(ok, tostring(err))
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
            local rows = s.index.sk:select{}
            table.sort(rows, function(a, b) return a[1] < b[1] end)
            t.assert_equals(rows, s:select{})
        end
    end, {cg.params.engine})
end)

g.after_each(function(cg)
    cg.server:exec(function()
        for _, name in ipairs({'ERRINJ_BUILD_INDEX_DELAY', 'ERRINJ_WAL_DELAY',
                              'ERRINJ_WAL_WRITE', 'ERRINJ_VY_DUMP_DELAY'}) do
            box.error.injection.set(name, false)
        end
        box.error.injection.set('ERRINJ_BUILD_INDEX_PREPARE_COUNTDOWN', -1)
        box.rollback()
        box.cfg{replication_synchro_quorum = 1, replication_synchro_timeout = 5}
        for _, name in ipairs({'test', 'other'}) do
            if box.space[name] then box.space[name]:drop() end
        end
        if box.func.build_key then box.func.build_key:drop() end
        rawset(_G, 'index_build_test', nil)
    end)
end)

g.test_duplicate_in_batch = function(cg)
    cg.server:exec(function()
        box.space.test:replace{2, 10}
        t.assert_error_covers({code = box.error.TUPLE_FOUND},
            box.space.test.create_index, box.space.test, 'sk',
            {parts = {{2, 'unsigned'}}})
        t.assert_equals(box.space._index_local:select{}, {})
        t.assert_equals(box.space.test:get(2), {2, 10})
    end)
end

g.test_own_changes_and_savepoint = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.begin()
        s:delete{1}
        s:insert{31, 10}
        local svp = box.savepoint()
        s:insert{32, 500}
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, s.insert, s,
                              {33, 500})
        -- Statement rollback must preserve the earlier claim on key 500.
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, s.insert, s,
                              {34, 500})
        box.rollback_to_savepoint(svp)
        s:insert{35, 500}
        box.commit()
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{10}, {31, 10})
        t.assert_equals(s.index.sk:get{500}, {35, 500})
    end)
end

g.test_delete_does_not_claim_secondary_key = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Concurrent active transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        local secondary_key = key * 10
        box.begin()
        t.assert_equals(s:get{key}, {key, secondary_key})
        s:delete{key}
        -- The deleted row is still ahead of the scan. Another transaction
        -- can move its key into the built prefix without aborting this delete.
        local writer = fiber.new(function() s:replace{1, secondary_key} end)
        writer:set_joinable(true)
        t.assert(writer:join())
        box.commit()
        _G.index_build_test.finish(f)
        t.assert_equals(s:get{key}, nil)
        t.assert_equals(s.index.sk:get{secondary_key}, {1, secondary_key})
        t.assert_equals(s.index.sk:get{10}, nil)
    end)
end

g.test_insert_rollback_does_not_abort_another_insert = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Concurrent active transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        local ready = fiber.channel(1)
        local proceed = fiber.channel(1)
        box.begin()
        s:insert{31, 700}
        local writer = fiber.new(function()
            box.begin()
            s:insert{32, 700}
            ready:put(true)
            t.assert(proceed:get(10))
            box.commit()
        end)
        writer:set_joinable(true)
        t.assert(ready:get(10))
        -- Neither insertion is prepared. Rolling back one of them does not
        -- restore an older owner of the secondary key.
        box.rollback()
        proceed:put(true)
        t.assert(writer:join())
        _G.index_build_test.finish(f)
        t.assert_equals(s:get{31}, nil)
        t.assert_equals(s.index.sk:get{700}, {32, 700})
    end)
end

g.test_batch_rollback_does_not_abort_writer = function(cg)
    t.skip_if(not cg.params.mvcc,
              'Yielding the progress trigger requires Memtx MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local captured = fiber.channel(1)
        local resume = fiber.channel(1)
        local rolled_back = fiber.channel(1)
        local pause = true
        local function on_progress(_, new)
            if not pause or not new or new[1] ~= s.id then return end
            pause = false
            box.on_rollback(function() rolled_back:put(true) end)
            captured:put(new[3][1])
            t.assert(resume:get(10))
        end
        box.space._index_local:on_replace(on_progress)
        local builder = fiber.new(function()
            return s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        -- The progress write follows capture but precedes batch prepare.
        t.assert_ge(captured:get(10), 2)
        box.begin()
        s:delete{1}
        s:insert{31, 10}
        -- A change elsewhere in the scanned range invalidates the batch.
        local other = fiber.new(function() s:replace{2, 2000} end)
        other:set_joinable(true)
        t.assert(other:join())
        -- Keep the next batch from preparing until the writer commits.
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        resume:put(true)
        t.assert(rolled_back:get(10))
        box.space._index_local:on_replace(nil, on_progress)
        local committed, err = pcall(box.commit)
        _G.index_build_test.finish(builder)
        -- Discarding captured rows must not abort this valid key transfer.
        t.assert(committed, tostring(err))
        t.assert_equals(s:get{1}, nil)
        t.assert_equals(s.index.sk:get{10}, {31, 10})
    end)
end

g.test_shared_write_claim_survives_rollback = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Concurrent active transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        for i, mode in ipairs({'savepoint', 'statement'}) do
            local pk = 29 + i * 2
            local key = 600 + i * 100
            box.begin()
            s:insert{pk, key}
            if mode == 'savepoint' then
                local svp = box.savepoint()
                s:replace{pk, key}
                box.rollback_to_savepoint(svp)
            else
                t.assert_error_covers({code = box.error.TUPLE_FOUND},
                                      s.insert, s, {pk + 1, key})
            end
            -- Rolling back the later statement must preserve the first
            -- insertion's claim, so another writer still conflicts with it.
            local writer = fiber.new(function() s:insert{pk + 1, key} end)
            writer:set_joinable(true)
            t.assert(writer:join())
            t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                                  box.commit)
            t.assert_equals(s:get{pk}, nil)
            t.assert_equals(s:get{pk + 1}, {pk + 1, key})
        end
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{700}, {32, 700})
        t.assert_equals(s.index.sk:get{800}, {34, 800})
    end)
end

g.test_last_write_claim_rollback = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Concurrent active transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.begin()
        local svp = box.savepoint()
        s:insert{31, 700}
        s:replace{31, 700}
        box.rollback_to_savepoint(svp)
        -- Both insertions were undone. Another writer must not abort this
        -- transaction for a key it no longer claims.
        local writer = fiber.new(function() s:insert{32, 700} end)
        writer:set_joinable(true)
        t.assert(writer:join())
        s:insert{33, 800}
        box.commit()
        _G.index_build_test.finish(f)
        t.assert_equals(s:get{31}, nil)
        t.assert_equals(s.index.sk:get{700}, {32, 700})
        t.assert_equals(s.index.sk:get{800}, {33, 800})
    end)
end

g.test_source_rollback_restores_unscanned_key = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Concurrent active transactions require MVCC')
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        local old_secondary_key = key * 10
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() s:replace{key, 1000 + key} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local tuple = s:get{key}
            box.commit()
            t.assert_equals(tuple, {key, 1000 + key})
        end)
        box.begin()
        -- The source is to the right of the cursor, so its prepared change
        -- has not touched the hidden index. The old key still looks free.
        s:insert{32, old_secondary_key}
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local ok = writer:join()
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_not(ok)
        t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                              box.commit)
        _G.index_build_test.finish(f)
        t.assert_equals(s:get{32}, nil)
        t.assert_equals(s.index.sk:get{old_secondary_key},
                        {key, old_secondary_key})
        t.assert_equals(s.index.sk:get{1000 + key}, nil)
    end)
end

g.test_own_replace_chain_and_savepoint = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.begin()
        s:replace{1, 700}
        local svp = box.savepoint()
        s:replace{1, 800}
        s:insert{31, 700}
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, s.insert, s,
                              {32, 800})
        box.rollback_to_savepoint(svp)
        -- Undoing the last replacement restores 700 and frees 800, even
        -- though neither change has been applied to the hidden index yet.
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, s.insert, s,
                              {32, 700})
        s:insert{32, 800}
        s:replace{1, 900}
        s:insert{33, 700}
        box.commit()
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{700}, {33, 700})
        t.assert_equals(s.index.sk:get{800}, {32, 800})
        t.assert_equals(s.index.sk:get{900}, {1, 900})
        t.assert_equals(s.index.sk:get{10}, nil)
    end)
end

g.test_multiple_statement_groups = function(cg)
    cg.server:exec(function(engine)
        local s = box.space.test
        local other = box.schema.space.create('other', {engine = engine})
        other:create_index('pk')
        local f = _G.index_build_test.start()
        box.begin()
        s:replace{1, 101}
        other:replace{1, 999, 'different format'}
        s:replace{2, 202}
        s:replace{1, 103}
        box.commit()
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{101}, nil)
        t.assert_equals(s.index.sk:get{103}, {1, 103})
        t.assert_equals(s.index.sk:get{202}, {2, 202})
    end, {cg.params.engine})
end

g.test_transaction_spans_two_builds = function(cg)
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local s = box.space.test
        local other = box.schema.space.create('other', {engine = engine})
        other:create_index('pk')
        for i = 1, 30 do other:insert{i, i * 10, 'old'} end
        local other_opts = {parts = {{2, 'unsigned'}, {3, 'string'}}}
        local first = _G.index_build_test.start()
        local second = fiber.new(function()
            other:create_index('sk', other_opts)
        end)
        second:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert(box.space._index_local:get{other.id, 1})
        end)
        box.begin()
        -- The same prefix belongs to different owners and different index
        -- definitions. Neither build may interpret the other build's keys.
        other:replace{2, 700, 'new'}
        s:replace{1, 700}
        local svp = box.savepoint()
        other:replace{2, 800, 'temporary'}
        s:replace{1, 800}
        box.rollback_to_savepoint(svp)
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, s.insert, s,
                              {31, 700})
        t.assert_error_covers({code = box.error.TUPLE_FOUND}, other.insert,
                              other, {32, 700, 'new'})
        s:insert{31, 800}
        other:insert{32, 800, 'temporary'}
        box.commit()
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local first_ok, first_err = first:join(10)
        local second_ok, second_err = second:join(10)
        t.assert(first_ok or second_ok)
        -- Publishing one schema may invalidate the other DDL transaction.
        -- Retry only that expected conflict after both build fibers finish.
        if not first_ok then
            t.assert_equals(first_err.code, box.error.TRANSACTION_CONFLICT)
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end
        if not second_ok then
            t.assert_equals(second_err.code, box.error.TRANSACTION_CONFLICT)
            other:create_index('sk', other_opts)
        end
        t.assert_equals(s.index.sk:get{700}, {1, 700})
        t.assert_equals(s.index.sk:get{800}, {31, 800})
        t.assert_equals(other.index.sk:get{700, 'new'}, {2, 700, 'new'})
        t.assert_equals(other.index.sk:get{800, 'temporary'},
                        {32, 800, 'temporary'})
        for _, space in ipairs({s, other}) do
            local rows = space.index.sk:select{}
            table.sort(rows, function(a, b) return a[1] < b[1] end)
            t.assert_equals(rows, space:select{})
            t.assert_equals(box.space._index_local:get{space.id, 1}, nil)
        end
    end, {cg.params.engine})
end

g.test_concurrent_rollback = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.begin()
        s:replace{1, 101}
        s:replace{2, 202}
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        t.assert_error(box.commit)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{10}, {1, 10})
        t.assert_equals(s.index.sk:get{20}, {2, 20})
    end)
end

g.test_scan_prepared_source = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        local writer = fiber.new(function() s:replace{key, 1000 + key} end)
        writer:set_joinable(true)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        -- Let the scan reach the prepared source, including subsequent batches.
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local marker = box.space._index_local:get{s.id, 1}
            box.commit()
            t.assert_ge(marker[3][1], key)
        end)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert(writer:join())
        _G.index_build_test.finish(f)
        box.begin({txn_isolation = 'read-confirmed'})
        t.assert_equals(s.index.sk:get{1000 + key}, {key, 1000 + key})
        box.commit()
    end)
end

g.test_multikey_nullable = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        s:truncate()
        s:replace{1, {10, 10, 20}}
        s:replace{2, {box.NULL, 30}}
        s:replace{3, {box.NULL}}
        s:create_index('sk', {parts = {{2, 'unsigned', path = '[*]',
                                      is_nullable = true,
                                      exclude_null = true}}})
        t.assert_equals(s.index.sk:select{10}, {{1, {10, 10, 20}}})
        t.assert_equals(s.index.sk:get{30}, {2, {box.NULL, 30}})
        t.assert_equals(s.index.sk:count(), 3)
    end)
end

g.test_old_view_in_other_space = function(cg)
    t.skip_if(cg.params.engine == 'memtx' and not cg.params.mvcc,
              'Read views require MVCC')
    cg.server:exec(function(engine)
        local fiber = require('fiber')
        local s = box.space.test
        local other = box.schema.space.create('other', {engine = engine})
        other:create_index('pk')
        other:replace{1, 'old'}
        box.begin()
        t.assert_equals(other:get{1}, {1, 'old'})
        local writer = fiber.new(function()
            box.begin()
            other:replace{1, 'new'}
            s:replace{1, 101}
            box.commit()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        writer:set_joinable(true)
        t.assert(writer:join())
        t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                              s.index.sk.get, s.index.sk, 101)
        t.assert_error_covers({code = box.error.TRANSACTION_CONFLICT},
                              box.commit)
    end, {cg.params.engine})
end

g.test_recovery = function(cg)
    cg.server:exec(function()
        local f = _G.index_build_test.start()
        box.space.test:replace{1, 101}
        _G.index_build_test.finish(f)
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.test
        t.assert_equals(s.index.sk:get{101}, {1, 101})
        t.assert_equals(s.index.sk:get{10}, nil)
        t.assert_equals(s.index.sk:count(), s:count())
        t.assert_equals(box.space._index_local:select{}, {})
    end)
end

g.test_functional_rollback = function(cg)
    t.skip_if(cg.params.engine ~= 'memtx', 'Functional indexes require Memtx')
    cg.server:exec(function()
        local s = box.space.test
        box.schema.func.create('build_key', {
            is_sandboxed = true, is_deterministic = true,
            body = 'function(tuple) return {tuple[2]} end',
        })
        local f = _G.index_build_test.start({func = 'build_key',
                                           parts = {{1, 'unsigned'}}})
        box.begin()
        s:replace{1, 101}
        s:replace{2, 202}
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        t.assert_error(box.commit)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{10}, {1, 10})
        t.assert_equals(s.index.sk:get{20}, {2, 20})
    end)
end

g.test_prepared_source_rollback = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local f = _G.index_build_test.start()
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() s:replace{key, 1000 + key} end)
        writer:set_joinable(true)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local marker = box.space._index_local:get{s.id, 1}
            box.commit()
            t.assert_ge(marker[3][1], key)
        end)
        box.error.injection.set('ERRINJ_WAL_WRITE', true)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert_not(writer:join())
        t.assert_not(f:join())
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(s:get{key}, {key, key * 10})
        -- A fresh attempt must not reuse the failed attempt's marker or rows.
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, s:select{})
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end)
end

g.test_dml_during_dump = function(cg)
    t.skip_if(cg.params.engine ~= 'vinyl', 'Only Vinyl dumps its built index')
    cg.server:exec(function()
        local s = box.space.test
        box.snapshot()
        t.helpers.retrying({}, function()
            t.assert_equals(box.stat.vinyl().scheduler.tasks_inprogress, 0)
        end)
        local dump_count = box.stat.vinyl().scheduler.dump_count
        local f = _G.index_build_test.start()
        box.error.injection.set('ERRINJ_VY_DUMP_DELAY', true)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
            t.assert_gt(box.stat.vinyl().scheduler.tasks_inprogress, 0)
            t.assert_equals(box.stat.vinyl().scheduler.dump_count, dump_count)
        end)
        -- The primary is already on disk, so the blocked task dumps the
        -- hidden secondary index. Both writes must stay behind this dump.
        s:replace{1, 101}
        s:replace{100, 1000}
        t.assert_equals(s.index.pk:stat().memory.rows, 2)
        box.error.injection.set('ERRINJ_VY_DUMP_DELAY', false)
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:stat().disk.rows, 30)
        t.assert_equals(s.index.sk:stat().memory.rows, 3)
        t.assert_equals(s.index.pk:stat().memory.rows, 2)
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.test
        t.assert_equals(s.index.sk:get{101}, {1, 101})
        t.assert_equals(s.index.sk:get{1000}, {100, 1000})
        t.assert_equals(s.index.sk:get{10}, nil)
    end)
end

g.test_partial_prepare_failure = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        box.error.injection.set('ERRINJ_BUILD_INDEX_PREPARE_COUNTDOWN', 1)
        t.assert_error_covers({code = box.error.INJECTION}, s.create_index, s,
                              'sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:select{}, {})
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, s:select{})
        box.snapshot()
    end)
end

g.test_partial_multikey_failure = function(cg)
    t.skip_if(cg.params.engine ~= 'vinyl', 'Direct Vinyl multikey insertion')
    cg.server:exec(function()
        local s = box.space.test
        s:truncate()
        s:insert{1, {10, 10, 20, 30}}
        box.error.injection.set('ERRINJ_VY_BUILD_INSERT_COUNTDOWN', 1)
        local opts = {parts = {{2, 'unsigned', path = '[*]'}}}
        t.assert_error_covers({code = box.error.INJECTION}, s.create_index, s,
                              'sk', opts)
        t.assert_equals(s.index.sk, nil)
        s:create_index('sk', opts)
        t.assert_equals(s.index.sk:count(), 3)
        box.snapshot()
    end)
end

g.test_partial_concurrent_prepare_failure = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        local f = _G.index_build_test.start()
        box.begin()
        s:replace{1, 101}
        s:replace{2, 202}
        box.error.injection.set('ERRINJ_BUILD_INDEX_PREPARE_COUNTDOWN', 1)
        t.assert_error_covers({code = box.error.INJECTION}, box.commit)
        _G.index_build_test.finish(f)
        t.assert_equals(s.index.sk:get{10}, {1, 10})
        t.assert_equals(s.index.sk:get{20}, {2, 20})
    end)
end

g.test_synchronous_source = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        box.ctl.promote()
        s:alter{is_sync = true}
        local f = _G.index_build_test.start()
        local key = box.space._index_local:get{s.id, 1}[3][1] + 1
        box.cfg{replication_synchro_quorum = 2,
                replication_synchro_timeout = 1000}
        local writer = fiber.new(function() s:replace{key, 1000 + key} end)
        writer:set_joinable(true)
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.helpers.retrying({}, function()
            box.begin({txn_isolation = 'read-committed'})
            local marker = box.space._index_local:get{s.id, 1}
            box.commit()
            t.assert_ge(marker[3][1], key)
        end)
        t.assert_not_equals(writer:status(), 'dead')
        t.assert_not_equals(f:status(), 'dead')
        box.cfg{replication_synchro_quorum = 1, replication_synchro_timeout = 5}
        t.assert(writer:join())
        _G.index_build_test.finish(f)
    end)
end
