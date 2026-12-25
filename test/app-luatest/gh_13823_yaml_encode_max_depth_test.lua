local yaml = require('yaml')
local t = require('luatest')
local g = t.group()

-- Returns a map nested `depth` times: {k = {k = ... {} ...}}.
local function nested_map(depth)
    local value = {}
    for _ = 2, depth do
        value = {k = value}
    end
    return value
end

-- Returns an array nested `depth` times: {{... {} ...}}.
local function nested_array(depth)
    local value = {}
    for _ = 2, depth do
        value = {value}
    end
    return value
end

-- Returns a map nested `depth` times through its keys.
local function nested_key(depth)
    local value = {}
    for _ = 2, depth do
        value = {[value] = true}
    end
    return value
end

g.test_too_deep = function()
    for _, f in ipairs({nested_map, nested_array, nested_key}) do
        t.assert_error_msg_equals('Too high nest level', yaml.encode,
                                  f(100000))
        t.assert_error_msg_equals('Too high nest level', yaml.encode,
                                  f(129))
        t.assert(yaml.encode(f(128)))
        t.assert_error_msg_equals('Too high nest level', yaml.encode,
                                  f(11), {encode_max_depth = 10})
        t.assert(yaml.encode(f(10), {encode_max_depth = 10}))
    end
    -- The encoder is still usable after the error.
    t.assert_equals(yaml.decode(yaml.encode({ok = true})), {ok = true})
end

g.test_too_deep_serialize = function()
    local o = setmetatable({}, {
        __serialize = function() return nested_map(100000) end,
    })
    t.assert_error_msg_equals('Too high nest level', yaml.encode, {o, o})
    o = setmetatable({}, {
        __serialize = function() return nested_map(10) end,
    })
    t.assert_equals(yaml.decode(yaml.encode({o, o})),
                    {nested_map(10), nested_map(10)})
end

g.test_deep_as_nil = function()
    local opts = {encode_max_depth = 2, encode_deep_as_nil = true}
    t.assert_equals(yaml.encode({a = {b = {c = 1}}}, opts),
                    '---\na:\n  b: null\n...\n')
    t.assert_equals(yaml.encode({1, {2, {3}}}, opts),
                    '---\n- 1\n- - 2\n  - null\n...\n')
    t.assert_equals(yaml.decode(yaml.encode(nested_map(100000), opts)),
                    {k = {k = box.NULL}})
end

g.test_deep_references = function()
    local opts = {encode_max_depth = 2, encode_deep_as_nil = true}
    -- A cyclic reference is still dumped as an alias.
    local cycle = {}
    cycle.self = cycle
    t.assert_equals(yaml.encode(cycle, opts), '--- &0\nself: *0\n...\n')
    -- A table referenced only from too deep is not anchored.
    local s = {1}
    t.assert_equals(yaml.encode({{s}, s}, opts),
                    '---\n- - null\n- - 1\n...\n')
    -- A table referenced at an allowed depth is anchored there.
    t.assert_equals(yaml.encode({{s}, s, s}, opts),
                    '---\n- - null\n- &0\n  - 1\n- *0\n...\n')
end
