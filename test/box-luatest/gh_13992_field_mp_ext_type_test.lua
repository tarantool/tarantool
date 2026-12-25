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

-- Unknown MessagePack extensions with IDs above 31 must be accepted only
-- by 'any' fields.
g.test_unknown_ext_type_above_31 = function(cg)
    cg.server:exec(function()
        local key_def = require('key_def')
        local msgpack = require('msgpack')

        local function ext(id)
            return msgpack.object_from_raw(string.char(0xd4, id, 0))
        end

        local function accepts(field_type, id)
            local kd = key_def.new({{fieldno = 1, type = field_type}})
            return pcall(kd.validate_key, kd, {ext(id)})
        end

        for _, id in ipairs({31, 32, 33, 64, 127}) do
            t.assert(accepts('any', id), id)
            for _, field_type in ipairs({'decimal', 'scalar', 'number',
                                         'uuid', 'datetime'}) do
                t.assert_not(accepts(field_type, id),
                             field_type .. ' ' .. id)
            end
        end

        local s = box.schema.space.create('test', {format = {
            {name = 'id', type = 'unsigned'},
            {name = 'any', type = 'any'},
            {name = 'decimal', type = 'decimal', is_nullable = true},
        }})
        s:create_index('pk')
        s:insert({1, ext(32)})
        s:insert({2, ext(33)})
        t.assert_equals(s:count(), 2)
        local ok, err = pcall(s.insert, s, {3, 0, ext(33)})
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.FIELD_TYPE)
    end)
end
