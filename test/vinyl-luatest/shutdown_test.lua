local server = require('luatest.server')
local fiber = require('fiber')
local t = require('luatest')

local g = t.group()

g.before_each(function(cg)
    cg.server = server:new({
        box_cfg = {log_level = 'verbose'},
    })
    cg.server:start()
end)

g.after_each(function(cg)
    if cg.server ~= nil then
        cg.server:drop()
    end
end)

local function test_no_hang_on_shutdown(server)
    local channel = fiber.channel()
    fiber.create(function()
        server:stop()
        channel:put('finished')
    end)
    t.assert(channel:get(60) ~= nil)
end

-- Test we interrupt wait on vinyl dump caused by index creation.
-- Case 1. No snapshot is in progress.
g.test_shutdown_vinyl_dump = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        box.schema.create_space('test', {engine = 'vinyl'})
        box.space.test:create_index('pk')
        fiber.set_slice(100)
        box.begin()
        for i=1,10000 do
            box.space.test:insert{i, i}
        end
        box.commit()
        box.error.injection.set('ERRINJ_VY_RUN_WRITE_STMT_TIMEOUT', 0.01)
        fiber.new(function()
            box.space.test:create_index('sk', {parts = {2}})
        end)
    end)
    -- There are other yields before dump on vinyl index creation.
    t.helpers.retrying({}, function()
        t.assert(cg.server:grep_log('dump started'))
    end)
    test_no_hang_on_shutdown(cg.server)
end

-- Test we interrupt wait on vinyl dump caused by index creation.
-- Case 2. Snapshot is in progress.
g.test_shutdown_vinyl_dump_during_snapshot = function(cg)
    t.tarantool.skip_if_not_debug()
    local dump_count = cg.server:exec(function()
        local fiber = require('fiber')
        box.schema.create_space('test', {engine = 'vinyl'})
        box.space.test:create_index('pk')
        fiber.set_slice(100)
        box.begin()
        for i=1,10000 do
            box.space.test:insert{i, i}
        end
        box.commit()
        box.error.injection.set('ERRINJ_VY_RUN_WRITE_STMT_TIMEOUT', 0.01)
        local dump_count = box.stat.vinyl().scheduler.dump_count
        fiber.new(function()
            box.snapshot()
        end)
        return dump_count
    end)
    t.helpers.retrying({}, function()
        t.assert(cg.server:grep_log('vinyl checkpoint started'))
    end)
    cg.server:exec(function(dump_count)
        local fiber = require('fiber')
        local s = box.space.test
        local builder
        local cursor_commit_csw
        local function on_progress(old, new)
            if old ~= nil and old[1] == s.id and new == nil then
                box.on_commit(function()
                    cursor_commit_csw = builder:csw()
                end)
            end
        end
        box.space._index_local:on_replace(on_progress)
        builder = fiber.new(function()
            s:create_index('sk', {parts = {2}})
        end)
        -- After cursor deletion commits, the builder's next yield waits
        -- for the checkpoint in vy_scheduler_dump(). Reach that wait so
        -- shutdown cannot pass merely by cancelling the batch scan.
        -- The unchanged dump count proves Vinyl's checkpoint is still pending.
        t.helpers.retrying({timeout = 60}, function()
            t.assert_is_not(cursor_commit_csw, nil)
            t.assert_equals(builder:status(), 'suspended')
            t.assert_gt(builder:csw(), cursor_commit_csw)
            t.assert_equals(box.stat.vinyl().scheduler.dump_count, dump_count)
            t.assert(box.info.gc().checkpoint_is_in_progress)
        end)
        box.space._index_local:on_replace(nil, on_progress)
    end, {dump_count})
    test_no_hang_on_shutdown(cg.server)
end

local g_cbus = t.group('cbus')

g_cbus.before_each(function(cg)
    cg.server = server:new({
        box_cfg = {log_level = 'verbose'},
        env = {
            TARANTOOL_RUN_BEFORE_BOX_CFG = [[
                local tweaks = require('internal.tweaks')
                tweaks.box_fiber_pool_idle_timeout = 0.01
            ]]
        }
    })
    cg.server:start()
end)

g_cbus.after_each(function(cg)
    if cg.server ~= nil then
        cg.server:drop()
    end
end)

-- Same as test_shutdown_vinyl_dump but with extra tune to make
-- sure cbus is able to spawn new fiber during shutdown.
g_cbus.test_shutdown_with_cbus_no_idle_fibers = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        box.schema.create_space('test', {engine = 'vinyl'})
        box.space.test:create_index('pk')
        fiber.set_slice(100)
        box.begin()
        for i=1,10000 do
            box.space.test:insert{i, i}
        end
        box.commit()
        box.error.injection.set('ERRINJ_VY_RUN_WRITE_STMT_TIMEOUT', 0.01)
        fiber.new(function()
            box.space.test:create_index('sk', {parts = {2}})
            -- Delay client shutdown to extinct idle fibers in fibers pool.
            fiber.sleep(1.0)
        end)
    end)
    -- There are other yields before dump on vinyl index creation.
    t.helpers.retrying({}, function()
        t.assert(cg.server:grep_log('dump started'))
    end)
    test_no_hang_on_shutdown(cg.server)
end
