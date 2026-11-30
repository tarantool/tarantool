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

g.test_read_view_neighbor_validates_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local e = require('experimental.embedding').new
        s:replace{2, e({1, 0})}
        s:insert{0, e({1, 0})}
        local rv = box.read_view.open()
        rv:with(function()
            local idx = rv.space.vector_read_contract.index.vec
            t.assert_equals(idx:select({{1, 0}}, {
                iterator = 'NEIGHBOR', limit = 0,
            }), {})
            for _, opts in ipairs({
                {iterator = 'NEIGHBOR'},
                {iterator = 'NEIGHBOR', limit = 1025},
            }) do
                t.assert_error_covers({
                    code = box.error.UNSUPPORTED,
                    message = 'VECTOR index does not support limits above 1024',
                }, idx.select, idx, {{1, 0}}, opts)
            end
            local row = s:get{1}
            local pos = idx:tuple_pos(row)
            t.assert_equals(pos, s.index.vec:tuple_pos(row))
            local calls = 0
            local id = setmetatable({}, {__serialize = function()
                calls = calls + 1
                return row[1]
            end})
            for _, opts in ipairs({
                {iterator = 'NEIGHBOR', limit = 1, offset = 1},
                {iterator = 'NEIGHBOR', limit = 1, fetch_pos = true},
                {iterator = 'NEIGHBOR', limit = 1, after = ''},
                {iterator = 'NEIGHBOR', limit = 1, after = 'pos'},
                {iterator = 'NEIGHBOR', limit = 1, after = row},
                {iterator = 'NEIGHBOR', limit = 1, after = pos},
                {iterator = 'NEIGHBOR', limit = 1, after = {id, row[2]}},
            }) do
                t.assert_error_covers({
                    code = box.error.UNSUPPORTED,
                    message = 'VECTOR index does not support pagination',
                }, idx.select, idx, {{1, 0}}, opts)
            end
            t.assert_equals(calls, 1)
            local iter_err = {
                code = box.error.UNSUPPORTED,
                message = 'VECTOR read view does not support iteration',
            }
            for _, after in ipairs({row, row:totable()}) do
                t.assert_error_covers(iter_err, idx.pairs, idx, {{1, 0}},
                                      {iterator = 'NEIGHBOR', after = after})
            end
            local opts = {iterator = 'NEIGHBOR', limit = 1}
            for _, key in ipairs({{}, {{1, 0}, {0, 1}}}) do
                t.assert_error_covers({code = box.error.EXACT_MATCH},
                                      idx.select, idx, key, opts)
            end
            local rows = idx:select({{1, 0}}, {
                iterator = box.index.NEIGHBOR, limit = 1, offset = 0,
                fetch_pos = false, filter = {field = 'id', values = {2}},
            })
            t.assert_equals(rows, {{0, e({1, 0})}})
            t.assert_equals(select('#', idx:select({{1, 0}}, opts)),
                            idx._ffi and 2 or 1)
            local all = idx:select({{1, 0}}, {
                iterator = 'NEIGHBOR', limit = 1024,
            })
            t.assert_equals(all, {{0, e({1, 0})}, {1, e({1, 0})},
                                  {2, e({1, 0})}})
        end)
        rv:close()
    end)
end

g.test_read_view_duplicate_nodes_do_not_consume_limit = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local e = require('experimental.embedding').new
        s:insert{3, e({2, 1})}
        s:replace{1, e({3, 1})}
        s:delete{3}
        s:replace{1, e({1, 0})}
        local rv = box.read_view.open()
        local rows = rv:with(function()
            return rv.space.vector_read_contract.index.vec:select({{1, 0}}, {
                iterator = 'NEIGHBOR', limit = 2,
            })
        end)
        rv:close()
        t.assert_equals(rows, {{1, e({1, 0})}, {2, e({0, 1})}})
    end)
end

g.test_read_view_duplicate_nodes_do_not_consume_search_width = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local e = require('experimental.embedding').new
        s:truncate()
        s.index.vec:drop()
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'l2', parts = {{2, 'embedding'}},
                               opts = {m = 4, ef_construction = 4,
                                       ef_search = 1}})
        s:insert{1, e({0, 0})}
        s:insert{2, e({100, 0})}
        box.begin()
        for _ = 1, 2 do
            s:replace{1, e({1, 0})}
            s:replace{1, e({0, 0})}
        end
        box.commit()
        local expected = {{1, e({0, 0})}, {2, e({100, 0})}}
        t.assert_equals(s.index.vec:search({0, 0}, {limit = 2}), expected)
        local rv = box.read_view.open()
        local rows = rv:with(function()
            return rv.space.vector_read_contract.index.vec:select({{0, 0}}, {
                iterator = 'NEIGHBOR', limit = 2,
            })
        end)
        rv:close()
        t.assert_equals(rows, expected)
    end)
end

g.test_read_view_embedding_cursor = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_read_contract
        s:truncate()
        s.index.vec:drop()
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                              distance = 'l2', unique = false,
                              parts = {{2, 'embedding'}}})
        for i = 1, 70 do s:insert{i, embedding.new({i, 0})} end
        local rv = box.read_view.open()
        s:delete{1}
        s:replace{2, embedding.new({100, 0})}
        helper.compact_and_wait(s.index.vec)
        s:drop()
        rv:with(function()
            local idx = rv.space.vector_read_contract.index.vec
            t.assert_error_covers({code = box.error.UNSUPPORTED},
                function()
                    idx:pairs({embedding.new({0, 0})}, {iterator = 'NEIGHBOR'})
                end)
            local rows = idx:select({embedding.new({0, 0})},
                                    {iterator = 'NEIGHBOR', limit = 70})
            t.assert_equals(#rows, 70)
            for i, row in ipairs(rows) do
                t.assert_equals(row[1], i)
                t.assert_equals(embedding.totable(row[2]), {i, 0})
            end
            local unsupported = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
            t.assert_error_covers(unsupported, idx.count, idx)
            t.assert_error_covers(unsupported, idx.pairs, idx)
            t.assert_error_covers(unsupported, idx.select, idx, {},
                                  {iterator = 'ALL', limit = 1})
            t.assert_error_covers({code = box.error.UNSUPPORTED},
                                  idx.count, idx, {{0, 0}},
                                  {iterator = 'NEIGHBOR'})
            t.assert_equals(rv.space.vector_read_contract.index.pk:count(), 70)
        end)
        rv:close()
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
