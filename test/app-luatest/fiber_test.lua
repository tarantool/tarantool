local fiber = require('fiber')
local t = require('luatest')
local g = t.group('fiber')

-- Test __serialize metamethod of the fiber.
g.test_serialize = function()
    local f = fiber.new(function() end)
    local fid = f:id()
    f:name('test fiber')

    -- Serialize a ready fiber.
    t.assert_equals(f:__serialize(),
                    { id = fid, name = 'test fiber', status = 'suspended' })

    -- gh-4265: Serializing a finished fiber should not raise an error.
    fiber.yield()
    t.assert_equals(f:__serialize(), { id = fid, status = 'dead' })

    -- Serialize a running fiber.
    t.assert_equals(fiber.self():__serialize(),
                    { id = fiber.self():id(),
                      name = 'luatest',
                      status = 'running' })
end

-- Test __tostring metamethod of the fiber.
g.test_tostring = function()
    local f = fiber.new(function() end)
    local fid = f:id()

    t.assert_equals(tostring(f), "fiber: " .. fid)

    -- gh-4265: Printing a finished fiber should not raise an error.
    fiber.yield()
    t.assert_equals(tostring(f), "fiber: " .. fid .. " (dead)")
end

g.test_gh_9406_shutdown_with_lingering_fiber_join = function()
    local script = [[
        local fiber = require('fiber')

        local f = nil
        fiber.create(function()
            while f == nil do
                fiber.sleep(0.1)
            end
            fiber.join(f)
        end)
        f = fiber.new(function()
            fiber.sleep(1000)
        end)
        f:set_joinable(true)
        fiber.sleep(0.2)
        os.exit()
    ]]
    local tarantool_bin = arg[-1]
    local cmd = string.format('%s -e "%s"', tarantool_bin, script)
    t.assert(os.execute(cmd) == 0)
end

g.test_gh_10187_no_memory_leak_on_dead_fiber_search = function()
    local f = fiber.new(function() end)
    f:set_joinable(true)
    f:wakeup()
    fiber.yield()
    local x = fiber.find(f:id())
    -- Check found the fiber object is the same as the one created after the
    -- fiber became dead.
    t.assert_equals(x, f)
    -- Check we cannot access dead fiber storage.
    t.assert_error_covers({
        type = 'IllegalParams',
        message = 'the fiber is dead',
    }, x.__index, x, 'storage')
    -- Check fiber object is GC after fiber is joined.
    local weak_table = setmetatable({}, {__mode = 'v'})
    weak_table.fiber = f
    x:join()
    f = nil -- luacheck: no unused
    x = nil -- luacheck: no unused
    collectgarbage()
    t.assert_equals(weak_table.fiber, nil)
end

g.test_gh_10196_no_hang_on_self_join = function()
    local f = fiber.new(function()
        fiber.self():join()
    end)
    f:set_joinable(true)
    f:wakeup()
    fiber.yield()
    local ok, res = f:join()
    t.assert_not(ok)
    t.assert_covers(res:unpack(), {
        type = 'IllegalParams',
        message = 'cannot join itself',
    })
end

g.test_span_id = function()
    local function f1()
        fiber.sleep(10)
    end
    local span_id = 12345
    local self = fiber.self()
    fiber._internal.set_span_id(self, span_id)
    local res = fiber._internal.get_span_id(self)
    t.assert_equals(res, span_id)
    -- A fiber created with fiber.new() inherits the parent's span_id.
    local f_new = fiber.new(f1)
    res = fiber._internal.get_span_id(f_new)
    t.assert_equals(res, span_id)

    -- Same for fiber.create().
    local f_create = fiber.create(f1)
    res = fiber._internal.get_span_id(f_create)
    t.assert_equals(res, span_id)

    f_new:cancel()
    f_create:cancel()
    fiber._internal.set_span_id(self, 0)
end

g.test_trace_id = function()
    local function f1()
        fiber.sleep(10)
    end
    local trace_id_root_span_id = 12345
    local trace_id_root_fiber_id = 89
    local self = fiber.self()
    fiber._internal.set_trace_id(self, trace_id_root_span_id,
                                 trace_id_root_fiber_id)
    local res1, res2 = fiber._internal.get_trace_id(self)
    t.assert_equals(res1, trace_id_root_span_id)
    t.assert_equals(res2, trace_id_root_fiber_id)

    -- A fiber created with fiber.new() inherits the parent's trace_id.
    local f_new = fiber.new(f1)
    res1, res2 = fiber._internal.get_trace_id(f_new)
    t.assert_equals(res1, trace_id_root_span_id)
    t.assert_equals(res2, trace_id_root_fiber_id)

    -- Same for fiber.create().
    local f_create = fiber.create(f1)
    res1, res2 = fiber._internal.get_trace_id(f_create)
    t.assert_equals(res1, trace_id_root_span_id)
    t.assert_equals(res2, trace_id_root_fiber_id)

    f_new:cancel()
    f_create:cancel()
    fiber._internal.set_trace_id(self, 0, 0)
end
