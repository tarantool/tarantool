local t = require('luatest')
local server = require('luatest.server')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if box.space.test ~= nil then
            box.space.test:drop()
        end
    end)
end)

-- A map can't be updated by an integer key when it is updated by other
-- keys in the same request, regardless of the order of the operations.
g.test_update_map_by_int_and_str_keys = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:replace({1, {[42] = 1}})
        local msg = 'can not update map by non-string key'
        t.assert_error_covers({
            name = 'UPDATE_FIELD',
            field = "'[2].a'",
            details = msg,
        }, s.update, s, 1, {{'+', '[2][42]', 1}, {'=', '[2].a', 1}})
        t.assert_error_covers({
            name = 'UPDATE_FIELD',
            field = "'[2][42]'",
            details = msg,
        }, s.update, s, 1, {{'=', '[2].a', 1}, {'+', '[2][42]', 1}})

        -- The same when the integer key starts a route.
        s:replace({1, {[42] = {x = 1, y = 2}}})
        t.assert_error_covers({
            name = 'UPDATE_FIELD',
            field = "'[2].z'",
            details = msg,
        }, s.update, s, 1, {{'+', '[2][42].x', 1}, {'+', '[2][42].y', 1},
                            {'=', '[2].z', 1}})
        t.assert_equals(s:get(1), {1, {[42] = {x = 1, y = 2}}})

        -- A single integer key in a map is still updated fine.
        t.assert_equals(s:update(1, {{'+', '[2][42].x', 1},
                                     {'+', '[2][42].y', 1}}),
                        {1, {[42] = {x = 2, y = 3}}})
    end)
end
