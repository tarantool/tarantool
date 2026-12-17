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

-- The sysview engine supports only TREE indexes.
g.test_sysview_index_type = function(cg)
    cg.server:exec(function()
        local s = box.space._vspace
        for _, type in ipairs({'hash', 'rtree', 'bitset'}) do
            t.assert_error_covers({
                type = 'ClientError',
                code = box.error.INDEX_TYPE,
            }, box.space._index.insert, box.space._index,
            {s.id, 10, 'probe', type, {unique = false},
             {{0, 'unsigned'}}})
        end
        t.assert_equals(s.index[10], nil)
    end)
end

-- The service engine supports only TREE indexes.
g.test_service_index_type = function(cg)
    cg.server:exec(function()
        local s = box.space._session_settings
        t.assert_error_covers({
            type = 'ClientError',
            code = box.error.INDEX_TYPE,
        }, box.space._index.update, box.space._index,
        {s.id, 0}, {{'=', 4, 'hash'}})
        t.assert_equals(s.index[0].type, 'TREE')
    end)
end
