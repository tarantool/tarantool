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

g.test_upgrade = function(cg)
    cg.server:exec(function()
        t.assert_equals(box.space._index_local.engine, 'memtx')
        t.assert(box.space._index_local.is_local)
        box.schema.downgrade('3.9.0')
        t.assert_equals(box.space._index_local, nil)
        box.schema.upgrade()
        local s = box.space._index_local
        t.assert_equals(s.engine, 'memtx')
        t.assert(s.is_local)
        t.assert_equals(s:format(), {
            {name = 'space_id', type = 'unsigned'},
            {name = 'index_id', type = 'unsigned'},
            {name = 'cursor', type = 'array'},
        })
        t.assert_equals(s:select{}, {})
    end)
end
