local buffer = require('buffer')
local json = require('json')
local msgpack = require('msgpack')
local msgpackffi = require('msgpackffi')
local t = require('luatest')
local yaml = require('yaml')

-- Must be in sync with LUAL_SERIALIZE_CHAIN_MAX.
local CHAIN_MAX = 128
local ERRMSG = 'Too long __serialize chain - ' .. CHAIN_MAX + 1

local encoders = {
    json = function(obj) return json.decode(json.encode(obj)) end,
    msgpack = function(obj)
        return (msgpack.decode(msgpack.encode(obj)))
    end,
    msgpack_ibuf = function(obj)
        local buf = buffer.ibuf()
        msgpack.encode(obj, buf)
        return (msgpack.decode(buf.rpos, buf:size()))
    end,
    msgpackffi = function(obj)
        return (msgpackffi.decode(msgpackffi.encode(obj)))
    end,
    yaml = function(obj) return yaml.decode(yaml.encode(obj)) end,
}

local params = {}
for name in pairs(encoders) do
    table.insert(params, {encoder = name})
end

local g = t.group('gh_13824', params)

-- Return an object that needs `len` calls of __serialize to get `value`.
local function make_chain(len, value)
    for _ = 1, len do
        local next_value = value
        value = setmetatable({}, {
            __serialize = function() return next_value end,
        })
    end
    return value
end

local function check_error(cg, obj)
    local encode = encoders[cg.params.encoder]
    t.assert_error_msg_contains(ERRMSG, encode, obj)
    t.assert_error_msg_contains(ERRMSG, encode, {1, {key = obj}})
    t.assert_equals(encode({ok = true}), {ok = true})
end

g.test_self = function(cg)
    check_error(cg, setmetatable({}, {
        __serialize = function(self) return self end,
    }))
end

g.test_cycle = function(cg)
    local a, b = {}, {}
    setmetatable(a, {__serialize = function() return b end})
    setmetatable(b, {__serialize = function() return a end})
    check_error(cg, a)
end

g.test_endless_chain = function(cg)
    local mt = {}
    mt.__serialize = function() return setmetatable({}, mt) end
    check_error(cg, setmetatable({}, mt))
end

g.test_chain_length = function(cg)
    local encode = encoders[cg.params.encoder]
    local hinted = setmetatable({1, 2}, {__serialize = 'seq'})
    for _, len in ipairs({1, 2, CHAIN_MAX}) do
        t.assert_equals(encode(make_chain(len, {1, 2})), {1, 2})
        t.assert_equals(encode(make_chain(len, {a = 1})), {a = 1})
        t.assert_equals(encode(make_chain(len, hinted)), {1, 2})
        t.assert_equals(encode(make_chain(len, 'str')), 'str')
        t.assert_equals(encode({make_chain(len, 1), make_chain(len, 2)}),
                        {1, 2})
    end
    check_error(cg, make_chain(CHAIN_MAX + 1, {1, 2}))
    check_error(cg, make_chain(10000, {1, 2}))
end

g.test_userdata = function(cg)
    t.skip_if(cg.params.encoder == 'msgpackffi',
              'msgpackffi does not support userdata')
    local mt = {}
    mt.__serialize = function() return setmetatable({}, mt) end
    mt.__index = mt
    local ud = newproxy(true)
    debug.setmetatable(ud, mt)
    check_error(cg, ud)
end
