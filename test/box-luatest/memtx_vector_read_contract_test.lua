local server = require('luatest.server')
local t = require('luatest')

local g = t.group('memtx_vector_read_contract', {
    {mvcc = false, disable_ffi = false},
    {mvcc = false, disable_ffi = true},
    {mvcc = true, disable_ffi = false},
    {mvcc = true, disable_ffi = true},
})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
    cg.server:start()
    cg.server:exec(function(disable_ffi)
        require('internal.tweaks').box_read_view_ffi = not disable_ffi
        if disable_ffi then
            local ffi = require('ffi')
            ffi.cdef('void box_read_ffi_disable(void);')
            ffi.C.box_read_ffi_disable()
        end
    end, {cg.params.disable_ffi})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.schema.space.create('vector_read_contract')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                              unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.rollback()
        if box.space.vector_read_contract then
            box.space.vector_read_contract:drop()
        end
    end)
end)

g.test_pairs_rejected_and_primary_scan_available = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_read_contract
        local idx = s.index.vec
        local requests = idx:stat().search.requests
        local row = s:get{1}
        local pos = idx:tuple_pos(row)
        t.assert_type(pos, 'string')
        for _, after in ipairs({row, pos}) do
            t.assert_error_covers({
                code = box.error.UNSUPPORTED,
                message = 'VECTOR index does not support pagination',
            }, idx.select, idx, {{1, 0}},
               {iterator = 'NEIGHBOR', limit = 1, after = after})
        end
        local unsupported = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
        t.assert_error_covers(unsupported, idx.pairs, idx)
        t.assert_error_covers(unsupported, idx.pairs, idx, {},
                              {iterator = 'ALL'})
        t.assert_error_covers({code = box.error.UNSUPPORTED},
                              idx.pairs, idx, {{1, 0}},
                              {iterator = 'NEIGHBOR'})
        local expected = {{1, embedding.new({1, 0})},
                          {2, embedding.new({0, 1})}}
        t.assert_equals(s:pairs():totable(), expected)
        t.assert_equals(s.index.pk:pairs():totable(), expected)
        t.assert_equals(idx:stat().search.requests, requests)
        t.assert_equals(idx:select({{1, 0}},
            {iterator = 'NEIGHBOR', limit = 1}), {{1, embedding.new({1, 0})}})
        t.assert_equals(idx:search({0, 1}, {limit = 1}),
                        {{2, embedding.new({0, 1})}})
    end)
end

g.test_count_and_len_are_unsupported = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local idx = s.index.vec
        local unsupported = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
        t.assert_error_covers(unsupported, idx.count, idx)
        t.assert_error_covers(unsupported, idx.count, idx, {},
                              {iterator = 'ALL'})
        t.assert_error_covers(unsupported, idx.len, idx)
        t.assert_error_covers({code = box.error.UNSUPPORTED},
                              idx.count, idx, {{1, 0}}, {iterator = 'NEIGHBOR'})
        t.assert_equals(s:count(), 2)
    end)
end

g.test_c_iterator_and_count_contract = function(cg)
    cg.server:exec(function()
        local ffi = require('ffi')
        local msgpack = require('msgpack')
        local s = box.space.vector_read_contract
        local idx = s.index.vec
        for _, request in ipairs({
            {box.index.ALL, {}}, {box.index.NEIGHBOR, {{1, 0}}},
        }) do
            local key = msgpack.encode(request[2])
            local begin = ffi.cast('const char *', key)
            local it = ffi.C.box_index_iterator_with_offset(
                s.id, idx.id, request[1], begin, begin + #key, nil, nil, 0)
            t.assert(it == nil)
            local code = request[1] == box.index.ALL and
                         box.error.UNSUPPORTED_INDEX_FEATURE or
                         box.error.UNSUPPORTED
            t.assert_equals(box.error.last().code, code)
            local count = ffi.C.box_index_count(s.id, idx.id, request[1],
                                                begin, begin + #key)
            t.assert_equals(tonumber(count), -1)
            t.assert_equals(box.error.last().code, code)
        end
    end)
end

g.test_select_all_with_offset = function(cg)
    cg.server:exec(function()
        local idx = box.space.vector_read_contract.index.vec
        t.assert_error_covers({name = 'UNSUPPORTED_INDEX_FEATURE'},
                              idx.select, idx, {}, {iterator = 'ALL',
                                                    offset = 1, limit = 1})
    end)
end
