local embedding = require('experimental.embedding')
local ffi = require('ffi')
local msgpack = require('msgpack')
local msgpackffi = require('msgpackffi')
local server = require('luatest.server')
local t = require('luatest')

local g = t.group('embedding')
local g_box = t.group('embedding_box')

g.test_module = function()
    local value = embedding.new({1, -2, 0})
    t.assert(embedding.is(value))
    t.assert_not(embedding.is({1, -2, 0}))
    t.assert_not(embedding.is(require('varbinary').new('abcd')))
    local ptr = ffi.cast('struct embedding *', value)
    t.assert_error_msg_contains('expected an embedding', function()
        return #ptr
    end)
    for _, other in ipairs({ptr, ffi.typeof(value)}) do
        t.assert_not(embedding.is(other))
        t.assert_error_msg_contains('expected an embedding',
                                    embedding.totable, other)
    end
    t.assert_equals(#value, 3)
    t.assert_equals(value, embedding.new({1, -2, 0}))
    t.assert_not_equals(value, embedding.new({1, -2}))
    t.assert_not_equals(value, embedding.new({1, -2, 1}))
    t.assert_equals(embedding.totable(value), {1, -2, 0})
    t.assert_equals(tostring(value), 'embedding([1, -2, 0])')
end

g.test_constructor_validation = function()
    local dimension_error = 'embedding dimension must be in [1, 4096]'
    local shape_error = 'embedding must be a dense numeric array'
    local value_error = 'embedding coordinates must be finite float32'
    t.assert_error_msg_contains('Usage: experimental.embedding.new(array)',
                                embedding.new, 'x')
    t.assert_error_msg_contains(dimension_error, embedding.new, {})
    t.assert_error_msg_contains(shape_error, embedding.new, {1, bad = 2})
    for _, input in ipairs({'2', math.huge, 0 / 0, 1e100}) do
        t.assert_error_msg_contains(value_error, embedding.new, {input})
    end
    local large = {}
    for i = 1, 4096 do
        large[i] = 0
    end
    t.assert_equals(#embedding.new(large), 4096)
    large[4097] = 0
    t.assert_error_msg_contains(dimension_error, embedding.new, large)

    -- The hole must be rejected even if __index supplies a number.
    local sparse = setmetatable({1, 2, 3}, {__index = function() return 1 end})
    sparse[2] = nil
    t.assert_error_msg_contains(shape_error, embedding.new, sparse)
end

g.test_incomparable_key_def = function()
    local kd = require('key_def').new({{fieldno = 2, type = 'embedding'}})
    local value = embedding.new({1, 0})
    local tuple, key = {1, value}, {value}
    local reason = 'Unsupported field type: embedding'
    t.assert_error_msg_equals(reason, kd.compare, kd, tuple, tuple)
    t.assert_error_msg_equals(reason, kd.compare_with_key, kd, tuple, key)
    t.assert_error_msg_equals(reason, kd.compare_keys, kd, key, key)
    t.assert_error_msg_equals(reason, require('merger').new, kd, {})

    -- The embedding need not be the first incomparable part.
    local mixed = require('key_def').new({
        {fieldno = 1, type = 'array'},
        {fieldno = 2, type = 'embedding'},
    })
    local parts = {{1}, value}
    t.assert_error_msg_equals(reason, mixed.compare_keys, mixed, parts, parts)
    t.assert_error_msg_equals(reason, require('merger').new, mixed, {})
end

g.test_float32_roundtrip = function()
    local smallest = 2 ^ -149
    local value = embedding.new({1 + 2 ^ -24, -smallest, -1 / math.huge})
    local wire = '\xc7\x0c\x09\0\0\x80\x3f\x01\0\0\x80\0\0\0\x80'
    for _, codec in ipairs({msgpack, msgpackffi}) do
        t.assert_equals(codec.encode(value), wire)
        local decoded = codec.decode(wire)
        t.assert(embedding.is(decoded))
        local coords = embedding.totable(decoded)
        t.assert_equals(coords, {1, -smallest, 0})
        t.assert_equals(1 / coords[3], -math.huge)
        t.assert_equals(codec.decode(codec.encode({value, 7})), {value, 7})
    end
end

g.test_invalid_msgpack = function()
    local wire = '\xd6\x09\0\0\x80\x7f'
    local bad = ffi.new('struct embedding', 4)
    ffi.copy(bad.data, '\0\0\x80\x7f', 4)
    t.assert_error_msg_contains('expected an embedding', embedding.totable, bad)
    for _, codec in ipairs({msgpack, msgpackffi}) do
        t.assert_error_msg_contains('invalid embedding', codec.encode, bad)
        local reason = codec == msgpack and 'invalid extension' or
                       'invalid embedding'
        t.assert_error_msg_contains(reason, codec.decode, wire)
    end
    t.assert_error_msg_contains('invalid embedding', msgpack.decode_unchecked,
                                wire)
    t.assert_error_msg_contains('invalid extension', msgpack.object_from_raw,
                                '\x91' .. wire)
end

g.test_text_serializers = function()
    local value = embedding.new({1, -2, 0})
    local bad = ffi.new('struct embedding', 4)
    ffi.copy(bad.data, '\0\0\x80\x7f', 4)
    for _, name in ipairs({'json', 'yaml'}) do
        local codec = require(name).new()
        t.assert_error_msg_contains('invalid embedding', codec.encode, bad)
        for _, load_metatables in ipairs({true, false}) do
            codec.cfg({encode_load_metatables = load_metatables})
            local decoded = codec.decode(codec.encode({value, value, 7}))
            t.assert_equals(decoded, {{1, -2, 0}, {1, -2, 0}, 7})
        end
    end
    local json = require('json').new()
    json.cfg({encode_max_depth = 1, encode_deep_as_nil = true})
    t.assert_equals(json.encode({value}), '[null]')
end

g_box.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g_box.after_all(function(cg)
    cg.server:drop()
end)

g_box.test_lua_console_output = function(cg)
    cg.server:exec(function()
        local console = require('console')
        console.eval([=[\set output lua]=])
        local output = console.eval(
            "return {require('experimental.embedding').new{1, -2, 0}, 7}")
        console.eval([=[\set output yaml]=])
        t.assert_equals(assert(loadstring('return ' .. output))(),
                        {{1, -2, 0}, 7})
    end)
end

local function create_space(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('embedding_test', {format = {
            {name = 'id', type = 'unsigned'},
            {name = 'vec', type = 'embedding'},
            {name = 'other', type = 'any'},
        }})
        s:create_index('pk')
    end)
end

local function drop_space(cg)
    cg.server:exec(function() box.space.embedding_test:drop() end)
end

g_box.before_test('test_field_type', create_space)
g_box.after_test('test_field_type', drop_space)
g_box.test_field_type = function(cg)
    cg.server:exec(function()
        local s = box.space.embedding_test
        local varbinary = require('varbinary')
        t.assert_error_msg_contains('expected embedding, got array',
                                    s.insert, s, {2, {1, 0}, 1})
        t.assert_error_msg_contains('expected embedding, got blob',
                                    s.insert, s, {2, varbinary.new('abcd'), 1})
        local unsupported = "field type 'embedding' is not supported"
        local reasons = {
            tree = unsupported,
            hash = unsupported,
            bitset = 'BITSET index field type must be NUM or STR or VARBINARY',
            rtree = 'RTREE index field type must be ARRAY',
        }
        for kind, reason in pairs(reasons) do
            t.assert_error_msg_contains(reason, s.create_index, s, 'idx', {
                type = kind, unique = kind == 'hash',
                parts = {{2, 'embedding'}},
            })
        end
    end)
end

g_box.before_test('test_sql', create_space)
g_box.after_test('test_sql', drop_space)
g_box.test_sql = function(cg)
    cg.server:exec(function()
        local value = require('experimental.embedding').new({1, 0})
        box.space.embedding_test:insert({1, value, value})
        local ddl = box.execute('SHOW CREATE TABLE "embedding_test"')
        t.assert_equals(ddl.rows[1][2], {
            "Problem with field 'vec': SQL cannot declare an embedding field.",
        })
        local result, err = box.execute(
            'SELECT "vec" FROM "embedding_test" WHERE "id" = 1')
        t.assert_equals(result, nil)
        t.assert_equals(err.code, box.error.UNSUPPORTED)
        result, err = box.execute(
            'SELECT "other" FROM "embedding_test" WHERE "id" = 1')
        t.assert_equals(result, nil)
        t.assert_equals(err.code, box.error.UNSUPPORTED)
        result, err = box.execute('SELECT ?', {value})
        t.assert_equals(result, nil)
        t.assert_equals(err.code, box.error.SQL_BIND_TYPE)
    end)
end

g_box.before_test('test_protocol_and_recovery', create_space)
g_box.after_test('test_protocol_and_recovery', drop_space)
g_box.test_protocol_and_recovery = function(cg)
    local space = cg.server.net_box.space.embedding_test
    local row = {1, embedding.new({1, 0}), embedding.new({-2, 3})}
    space:insert(row)
    t.assert_equals(space:get({1}):totable(), row)
    cg.server:exec(function() box.snapshot() end)
    cg.server:restart()
    t.assert_equals(cg.server.net_box.space.embedding_test:get({1}):totable(),
                    row)
end
