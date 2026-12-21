local server = require('luatest.server')
local t = require('luatest')

local g = t.group('gh-14112-bitset-index-eq-var-len-keys')

g.before_all(function()
    g.server = server:new()
    g.server:start()
end)

g.after_all(function()
    g.server:drop()
end)

g.after_each(function()
    g.server:exec(function()
        if box.space.test ~= nil then
            box.space.test:drop()
        end
    end)
end)

-- gh-14112: EQ iterator of a bitset index returned keys that are longer than
-- the requested one or that differ only by trailing zero bytes.
for _, field_type in ipairs({'string', 'varbinary'}) do
    g['test_eq_' .. field_type] = function()
        g.server:exec(function(field_type)
            local function key(str)
                if field_type == 'varbinary' then
                    return require('varbinary').new(str)
                end
                return str
            end
            local s = box.schema.space.create('test')
            s:create_index('pk')
            local idx = s:create_index('bitset', {
                type = 'bitset', parts = {2, field_type}, unique = false,
            })
            local values = {'a', 'ab', 'a\0', 'a\0\0', ''}
            for i, v in ipairs(values) do
                s:insert{i, key(v)}
            end
            for i, v in ipairs(values) do
                local res = idx:select({key(v)}, {iterator = 'EQ'})
                t.assert_equals(#res, 1)
                t.assert_equals(res[1][1], i)
            end
            t.assert_equals(idx:count({key('a')}, {iterator = 'EQ'}), 1)
        end, {field_type})
    end
end
