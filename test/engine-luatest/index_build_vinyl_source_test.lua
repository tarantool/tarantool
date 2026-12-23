local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl_source')

g.before_each(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {
        vinyl_cache = 0, memtx_use_mvcc_engine = true,
    }})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

local function prepare_pending_source(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        for i = 1, 3 do s:insert{i, i * 10} end
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        -- All three source versions belong to one transaction. It prepares
        -- before the builder installs any concurrent DML callbacks.
        rawset(_G, 'index_build_source', fiber.new(function()
            box.begin()
            for i = 1, 3 do s:replace{i, i * 100} end
            box.commit()
        end))
        _G.index_build_source:set_joinable(true)
        t.helpers.retrying({}, function()
            local rows = box.atomic({txn_isolation = 'read-committed'},
                                   function() return s:select{} end)
            t.assert_equals(rows, {{1, 100}, {2, 200}, {3, 300}})
        end)
    end)
end

local function test_source_finishes_during_quota_wait(cg, rollback)
    prepare_pending_source(cg)
    cg.server:exec(function(rollback)
        local fiber = require('fiber')
        local s = box.space.test
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        -- The first row has captured its prepared source, but has not been
        -- inserted yet. Finish the source while the builder waits for quota.
        t.helpers.retrying({}, function()
            t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        end)
        box.error.injection.set('ERRINJ_WAL_WRITE', rollback)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        if rollback then
            t.assert_error_covers({code = box.error.WAL_IO}, function()
                local ok, err = _G.index_build_source:join(10)
                if not ok then error(err) end
            end)
        else
            t.assert(_G.index_build_source:join(10))
        end
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', false)
        t.assert(builder:join(10))
        local rows = box.atomic({txn_isolation = 'read-confirmed'},
                               function() return s.index.sk:select{} end)
        local expected = rollback and {{1, 10}, {2, 20}, {3, 30}} or
                                     {{1, 100}, {2, 200}, {3, 300}}
        t.assert_equals(rows, expected)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        box.snapshot()
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
    end, {rollback})
end

g.test_source_commit_during_quota_wait = function(cg)
    test_source_finishes_during_quota_wait(cg, false)
end

g.test_source_rollback_during_quota_wait = function(cg)
    test_source_finishes_during_quota_wait(cg, true)
end

local function test_batch_rollback_before_source(cg, rollback)
    prepare_pending_source(cg)
    cg.server:exec(function(rollback)
        local fiber = require('fiber')
        local s = box.space.test
        local opts = {parts = {{2, 'unsigned'}}}
        -- Fail after inserting one of the captured source rows. Both
        -- inserted and uninserted rows must detach their source callbacks.
        box.error.injection.set('ERRINJ_VY_BUILD_INSERT_COUNTDOWN', 1)
        local builder = fiber.new(function() s:create_index('sk', opts) end)
        builder:set_joinable(true)
        -- Batch rollback does not yield. After consuming the injection, the
        -- builder frees its rows and waits for WAL to clear the cursor.
        t.helpers.retrying({}, function()
            t.assert_equals(box.error.injection.get(
                                'ERRINJ_VY_BUILD_INSERT_COUNTDOWN'), -1)
        end)
        t.assert_not_equals(_G.index_build_source:status(), 'dead')
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)

        box.error.injection.set('ERRINJ_WAL_WRITE', rollback)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        if rollback then
            t.assert_error_covers({code = box.error.WAL_IO}, function()
                local ok, err = _G.index_build_source:join(10)
                if not ok then error(err) end
            end)
        else
            t.assert(_G.index_build_source:join(10))
        end
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        t.assert_error_covers({code = box.error.INJECTION}, function()
            local ok, err = builder:join(10)
            if not ok then error(err) end
        end)
        local expected = rollback and {{1, 10}, {2, 20}, {3, 30}} or
                                     {{1, 100}, {2, 200}, {3, 300}}
        s:create_index('sk', opts)
        t.assert_equals(s:select{}, expected)
        t.assert_equals(s.index.sk:select{}, expected)
        box.snapshot()
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
    end, {rollback})
end

g.test_batch_rollback_before_source_commit = function(cg)
    test_batch_rollback_before_source(cg, false)
end

g.test_batch_rollback_before_source_rollback = function(cg)
    test_batch_rollback_before_source(cg, true)
end

g.test_detached_source_commit_during_quota_wait = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        require('compat').replication_synchro_timeout = 'new'
        box.ctl.promote()
        local s = box.schema.space.create('test', {
            engine = 'vinyl', is_sync = true,
        })
        s:create_index('pk')
        s:insert{1, 10}
        box.cfg{replication_synchro_quorum = 2, txn_synchro_timeout = 1000}
        local source = fiber.new(function()
            box.begin()
            s:replace{1, 700}
            t.assert_error_covers({code = box.error.SYNC_TIMEOUT}, box.commit)
        end)
        source:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 1)
        end)
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', true)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        end)
        -- The captured source must remain usable after its caller exits.
        -- Confirmation later completes it in the limbo worker.
        box.cfg{txn_synchro_timeout = 0.01}
        t.assert(source:join(10))
        t.assert_equals(box.info.synchro.queue.len, 1)
        box.cfg{txn_synchro_timeout = 5}
        box.cfg{replication_synchro_quorum = 1}
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', false)
        t.assert(builder:join(10))
        t.assert_equals(s.index.sk:get{700}, {1, 700})
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        box.snapshot()
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
    end)
end
