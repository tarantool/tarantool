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

-- Index type must be compared as a whole, not up to the first NUL byte.
g.test_index_type_with_embedded_nul = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test')
        t.assert_error_covers({
            name = 'INDEX_TYPE',
            index = 'pk',
            space = 'test',
        }, s.create_index, s, 'pk', {type = 'tree\0suffix'})
        t.assert_equals(box.space._index:get({s.id, 0}), nil)
        t.assert_equals(s.index.pk, nil)

        t.assert_error_covers({name = 'INDEX_TYPE'},
                              box.space._index.insert, box.space._index,
                              {s.id, 0, 'pk', 'hash\0', {unique = true},
                               {{0, 'unsigned'}}})
        t.assert_equals(box.space._index:get({s.id, 0}), nil)

        -- A valid type is still accepted.
        local pk = s:create_index('pk', {type = 'tree'})
        t.assert_equals(pk.type, 'TREE')
        t.assert_error_covers({name = 'INDEX_TYPE'},
                              box.space._index.update, box.space._index,
                              {s.id, 0}, {{'=', 4, 'tree\0'}})
        t.assert_equals(box.space._index:get({s.id, 0})[4], 'tree')
    end)
end
