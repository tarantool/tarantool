local datetime = require('datetime')
local decimal = require('decimal')
local ffi = require('ffi')
local msgpack = require('msgpack')
local uuid = require('uuid')
local t = require('luatest')

local g = t.group()

local function new_userdata(value)
    local obj = newproxy(true)
    getmetatable(obj).__index = {
        __serialize = function() return value end,
    }
    return obj
end

local function new_cdata(value)
    local ctype = ffi.metatype('struct { int unused; }', {
        __index = {__serialize = function() return value end},
    })
    return ctype()
end

-- Checks that msgpack.encode() keeps the MsgPack extension returned by
-- the __serialize method of userdata and cdata.
g.test_serialize_to_ext = function()
    local values = {
        uuid.new(),
        decimal.new('1.5'),
        datetime.new({year = 2026, month = 12, day = 16}),
        datetime.interval.new({day = 1}),
        box.error.new(box.error.ILLEGAL_PARAMS, 'test'),
    }
    for _, value in ipairs(values) do
        for _, new_obj in ipairs({new_userdata, new_cdata}) do
            local obj = new_obj(value)
            t.assert_equals(msgpack.encode(obj), msgpack.encode(value))
        end
    end
end
