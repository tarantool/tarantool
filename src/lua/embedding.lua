-- SPDX-License-Identifier: BSD-2-Clause

local ffi = require('ffi')
local builtin = ffi.C

ffi.cdef([[
int memcmp(const char *s1, const char *s2, size_t n);
double embedding_f32le_load_double(const void *data, uint32_t index);
int embedding_f32le_store_double(void *data, uint32_t index, double value);
int mp_validate_embedding(const char *data, uint32_t len);
]])

local embedding_t = ffi.typeof('struct embedding')

local function is(value)
    -- ffi.istype also accepts pointers. ffi.typeof accepts the ctype
    -- object itself, which LuaJIT converts to its numeric type ID.
    return type(value) == 'cdata' and ffi.typeof(value) == embedding_t and
           tonumber(value) == nil
end

local function new(array)
    if type(array) ~= 'table' then
        error('Usage: experimental.embedding.new(array)', 2)
    end
    local dimension = #array
    if dimension < 1 or dimension > 4096 then
        error('embedding dimension must be in [1, 4096]', 2)
    end
    local value = ffi.new(embedding_t, dimension * 4)
    local count = 0
    for key, input in next, array do
        if type(key) ~= 'number' or key % 1 ~= 0 or
           key < 1 or key > dimension then
            error('embedding must be a dense numeric array', 2)
        end
        if type(input) ~= 'number' or
           builtin.embedding_f32le_store_double(value.data, key - 1,
                                                input) ~= 0 then
            error('embedding coordinates must be finite float32', 2)
        end
        count = count + 1
    end
    if count ~= dimension then
        error('embedding must be a dense numeric array', 2)
    end
    return value
end

local function totable(value)
    if not is(value) or
       builtin.mp_validate_embedding(value.data, ffi.sizeof(value)) ~= 0 then
        error('expected an embedding of finite float32 coordinates', 2)
    end
    local dimension = ffi.sizeof(value) / 4
    local array = table.new(dimension, 0)
    for i = 1, dimension do
        array[i] = builtin.embedding_f32le_load_double(value.data, i - 1)
    end
    return array
end

ffi.metatype(embedding_t, {
    __len = function(value)
        if not is(value) then
            error('expected an embedding', 2)
        end
        return ffi.sizeof(value) / 4
    end,
    __serialize = totable,
    __eq = function(a, b)
        return is(a) and is(b) and ffi.sizeof(a) == ffi.sizeof(b) and
               builtin.memcmp(a.data, b.data, ffi.sizeof(a)) == 0
    end,
    __tostring = function(value)
        return 'embedding([' .. table.concat(totable(value), ', ') .. '])'
    end,
})

return {new = new, is = is, totable = totable}
