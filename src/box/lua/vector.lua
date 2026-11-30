-- SPDX-License-Identifier: BSD-2-Clause

local embedding = require('experimental.embedding')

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
        if name ~= 'limit' then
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
    return vector, limit
end
