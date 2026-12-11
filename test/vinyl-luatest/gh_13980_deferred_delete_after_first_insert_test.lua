local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_upsert_delete_upsert_in_tx = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {
            engine = 'vinyl', defer_deletes = true,
        })
        s:create_index('pk')
        s:create_index('sk', {parts = {{2, 'unsigned'}}, unique = false})
        box.begin()
        s:upsert({1, 1}, {{'=', 2, 2}})
        s:delete({1})
        s:upsert({1, 1}, {{'=', 2, 2}})
        box.commit()
        box.snapshot()
        t.assert_equals(s:select(), {{1, 1}})
        t.assert_equals(s.index.sk:select(), {{1, 1}})
        s:drop()
    end)
end

g.test_blind_replace_reaches_secondary_index = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {
            engine = 'vinyl', defer_deletes = true,
        })
        s:create_index('pk')
        s:create_index('sk', {parts = {{2, 'unsigned'}}, unique = false})
        box.begin()
        s:insert({1, 1})
        s:replace({1, 2})
        s:delete({1})
        s:upsert({1, 2}, {{'=', 2, 3}})
        box.commit()
        box.snapshot()
        t.assert_equals(s:select(), {{1, 2}})
        t.assert_equals(s.index.sk:select(), {{1, 2}})
        s:drop()
    end)
end
