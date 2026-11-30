-- SPDX-License-Identifier: BSD-2-Clause

local embedding = require('experimental.embedding')

-- Bound filter values before MsgPack encoding, including sparse tables.
-- A serialization metatable must not change the validated array.
local function check_filter_values(array)
    local count = 0
    local last = 0
    local copy = getmetatable(array) ~= nil and {} or nil
    for k, v in next, array do
        if type(k) ~= 'number' or k < 1 or k > 65536 or k % 1 ~= 0 or
           (type(v) ~= 'number' and
            (type(v) ~= 'cdata' or tonumber(v) == nil)) then
            return nil
        end
        count = count + 1
        last = math.max(last, k)
        if copy ~= nil then
            copy[k] = v
        end
    end
    if count == last then
        return copy or array
    end
end

function box.internal.check_vector_search_args(index, vector, opts)
    if index.type ~= 'VECTOR' then
        box.error(box.error.UNSUPPORTED, index.type .. ' index',
                  'vector_search()', 3)
    end
    if not embedding.is(vector) then
        box.error(box.error.ILLEGAL_PARAMS, 'Expected an embedding', 3)
    end
    if opts == nil then
        opts = {}
    end
    if type(opts) ~= 'table' then
        box.error(box.error.ILLEGAL_PARAMS,
                  'VECTOR search options must be a table', 3)
    end
    for name in pairs(opts) do
        if name ~= 'limit' and name ~= 'with_distance' and
           name ~= 'timeout' and name ~= 'filter' and name ~= 'ef_search' then
            box.error(box.error.ILLEGAL_PARAMS,
                      'Unknown VECTOR search option: ' .. tostring(name), 3)
        end
    end
    local limit = opts.limit
    if limit == nil then
        box.error(box.error.UNSUPPORTED, 'VECTOR index',
                  'searches without a limit', 3)
    end
    if type(limit) ~= 'number' or limit % 1 ~= 0 or limit < 0 or
       limit > 4294967295 then
        box.error(box.error.ILLEGAL_PARAMS,
                  'limit must be an unsigned 32-bit integer', 3)
    end
    if limit > 1024 then
        box.error(box.error.UNSUPPORTED, 'VECTOR index', 'limits above 1024', 3)
    end
    local with_distance = opts.with_distance
    if with_distance ~= nil and type(with_distance) ~= 'boolean' then
        box.error(box.error.ILLEGAL_PARAMS,
                  'VECTOR with_distance must be boolean', 3)
    end
    local timeout = opts.timeout
    if timeout == nil then
        timeout = 1
    end
    if type(timeout) ~= 'number' or timeout ~= timeout or
       timeout <= 0 or timeout > 30 then
        box.error(box.error.ILLEGAL_PARAMS,
                  'VECTOR timeout must be in (0, 30]', 3)
    end
    local ef_search = opts.ef_search
    if ef_search == nil then
        ef_search = 0
    elseif type(ef_search) ~= 'number' or ef_search % 1 ~= 0 or
           ef_search < 1 or ef_search > 8192 then
        box.error(box.error.ILLEGAL_PARAMS,
                  'VECTOR ef_search must be in [1, 8192]', 3)
    end
    local filter_field
    local filter_values
    local filter = opts.filter
    if filter ~= nil then
        if type(filter) == 'table' then
            filter_field, filter_values = filter.field, filter.values
        end
        if type(filter_field) ~= 'string' or type(filter_values) ~= 'table' then
            box.error(box.error.ILLEGAL_PARAMS,
                      'VECTOR filter requires field and values', 3)
        end
        for name in pairs(filter) do
            if name ~= 'field' and name ~= 'values' then
                box.error(box.error.ILLEGAL_PARAMS,
                          'Unknown VECTOR filter option: ' .. tostring(name), 3)
            end
        end
        filter_values = check_filter_values(filter_values)
        if filter_values == nil then
            box.error(box.error.ILLEGAL_PARAMS,
                      'VECTOR filter requires an array of unsigned values', 3)
        end
    end
    return vector, limit, timeout, ef_search, filter_field, filter_values,
           with_distance or false
end
