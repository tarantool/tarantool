local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({
        box_cfg = {app_threads = 2},
        net_box_credentials = {user = 'admin'},
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_fields = function(cg)
    cg.server:exec(function()
        t.assert_type(box.runtime, 'table')
        t.assert_type(box.runtime.info, 'function')
        t.assert_equals(box.runtime, {
            info = box.runtime.info,
        })
        local info = box.runtime.info()
        t.assert_type(info, 'table')
        t.assert_type(info.lua, 'number')
        t.assert_type(info.tuple, 'number')
        t.assert_equals(info, {
            lua = info.lua,
            tuple = info.tuple,
        })
    end, {}, {_thread_id = 1})
end

g.test_lua_usage = function(cg)
    cg.server:exec(function()
        local digest = require('digest')
        collectgarbage('collect')
        local usage1 = box.runtime.info().lua
        local v = {} -- luacheck: no unused
        for i = 1, 100 do
            v[i] = digest.urandom(10 * 1000)
        end
        local usage2 = box.runtime.info().lua
        t.assert_almost_equals(usage2 - usage1, 1000 * 1000, 100 * 1000)
    end, {}, {_thread_id = 1})
end

g.test_tuple_usage = function(cg)
    cg.server:exec(function()
        collectgarbage('collect')
        local usage1 = box.runtime.info().tuple
        local v = {} -- luacheck: no unused
        for i = 1, 100 do
            v[i] = box.tuple.new({i, string.rep('x', 10 * 1000)})
        end
        local usage2 = box.runtime.info().tuple
        t.assert_almost_equals(usage2 - usage1, 1000 * 1000, 100 * 1000)
    end, {}, {_thread_id = 1})
end
