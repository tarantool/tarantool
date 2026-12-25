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

-- Options which don't apply to the new index type must be removed from
-- the Lua index object on alter.
g.test_alter_index_type = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        s:create_index('pk')
        local idx = s:create_index('sk', {
            parts = {{2, 'unsigned'}}, unique = false,
        })
        t.assert_equals(idx.unique, false)
        t.assert_equals(idx.dimension, nil)

        idx:alter({type = 'rtree', parts = {{2, 'array'}}})
        t.assert_equals(idx.type, 'RTREE')
        t.assert_equals(idx.unique, nil)
        t.assert_equals(idx.dimension, 2)

        idx:alter({type = 'tree', parts = {{2, 'unsigned'}}})
        t.assert_equals(idx.type, 'TREE')
        t.assert_equals(idx.unique, false)
        t.assert_equals(idx.dimension, nil)
    end)
end

-- Same on rollback of the alter.
g.test_alter_index_type_rollback = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        s:create_index('pk')
        local idx = s:create_index('sk', {
            parts = {{2, 'unsigned'}}, unique = false,
        })

        box.begin()
        idx:alter({type = 'rtree', parts = {{2, 'array'}}})
        t.assert_equals(idx.type, 'RTREE')
        t.assert_equals(idx.unique, nil)
        t.assert_equals(idx.dimension, 2)
        box.rollback()

        t.assert_equals(idx.type, 'TREE')
        t.assert_equals(idx.unique, false)
        t.assert_equals(idx.dimension, nil)
    end)
end
