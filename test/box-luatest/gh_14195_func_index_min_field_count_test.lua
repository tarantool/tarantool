local server = require('luatest.server')
local t = require('luatest')

local g = t.group('gh-14195-func-index-min-field-count')

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_func_index_parts_are_not_tuple_fields = function(cg)
    cg.server:exec(function()
        box.schema.func.create('f', {
            body = 'function(t) return {1, 2, 3} end',
            is_deterministic = true, is_sandboxed = true,
        })
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:create_index('fi', {func = 'f', unique = false,
                              parts = {{1, 'unsigned'}, {2, 'unsigned'},
                                       {3, 'unsigned'}}})
        s:create_index('i2', {parts = {{2, 'unsigned', is_nullable = true}},
                              unique = false})
        s:replace({1, 8})
        s:replace({2})
        s:replace({3})
        t.assert_equals(s:select(), {{1, 8}, {2}, {3}})
        t.assert_equals(s.index.i2:select(), {{2}, {3}, {1, 8}})
    end)
end
