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
        local unsupported = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
        t.assert_error_covers(unsupported, idx.pairs, idx)
        t.assert_error_covers(unsupported, idx.pairs, idx, {},
                              {iterator = 'ALL'})
        t.assert_error_covers(unsupported, idx.pairs, idx, {{1, 0}},
                              {iterator = 'NEIGHBOR'})
        local expected = {{1, embedding.new({1, 0})},
                          {2, embedding.new({0, 1})}}
        t.assert_equals(s:pairs():totable(), expected)
        t.assert_equals(s.index.pk:pairs():totable(), expected)
        t.assert_equals(idx:stat().search.requests, requests)
        t.assert_equals(idx:vector_search(embedding.new({0, 1}), {limit = 1}),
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
        t.assert_error_covers(unsupported, idx.count, idx, {{1, 0}},
                              {iterator = 'NEIGHBOR'})
        t.assert_equals(s:count(), 2)
    end)
end

g.test_c_iterator_and_count_contract = function(cg)
    cg.server:exec(function()
        local ffi = require('ffi')
        local msgpack = require('msgpack')
        local s = box.space.vector_read_contract
        local idx = s.index.vec
        local code = box.error.UNSUPPORTED_INDEX_FEATURE
        for _, request in ipairs({
            {box.index.ALL, {}}, {box.index.NEIGHBOR, {{1, 0}}},
        }) do
            local key = msgpack.encode(request[2])
            local begin = ffi.cast('const char *', key)
            local it = ffi.C.box_index_iterator_with_offset(
                s.id, idx.id, request[1], begin, begin + #key, nil, nil, 0)
            t.assert(it == nil)
            t.assert_equals(box.error.last().code, code)
            local count = ffi.C.box_index_count(s.id, idx.id, request[1],
                                                begin, begin + #key)
            t.assert_equals(tonumber(count), -1)
            t.assert_equals(box.error.last().code, code)
        end
    end)
end

g.test_read_view_search_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local e = require('experimental.embedding').new
        local rv = box.read_view.open()
        rv:with(function()
            local indexes = rv.space.vector_read_contract.index
            local idx = indexes.vec
            local vector = e({1, 0})
            local zero = {limit = 0}
            t.assert_equals(idx:vector_search(vector, zero), {})
            t.assert_error_covers({
                type = 'IllegalParams', message = 'Expected an embedding',
            }, idx.vector_search, idx, {1, 0}, zero)
            for _, key in ipairs({1, e({1})}) do
                t.assert_error_covers({type = 'IllegalParams'},
                                      idx.vector_search, idx, key, zero)
            end
            local unsupported = {code = box.error.UNSUPPORTED}
            t.assert_error_covers(unsupported, indexes.pk.vector_search,
                                  indexes.pk, vector, zero)
            for _, opts in ipairs({{}, {limit = 1025}}) do
                t.assert_error_covers(unsupported, idx.vector_search, idx,
                                      vector, opts)
            end
            for _, opts in ipairs({
                {limit = 1, iterator = 'NEIGHBOR'},
                {limit = 1, offset = 1},
                {limit = 1, fetch_pos = true},
                {limit = 1, after = 'pos'},
                {limit = 1, ef_search = 0},
                {limit = 1, filter = {field = 'vec', values = {1}}},
                {limit = 1, filter = {field = 'missing', values = {1}}},
                {limit = 1, filter = {field = 'id', values = {-1}}},
            }) do
                t.assert_error_covers({type = 'IllegalParams'},
                                      idx.vector_search, idx, vector, opts)
            end
            t.assert_error_covers({code = box.error.TIMEOUT},
                                  idx.vector_search, idx, vector,
                                  {limit = 1, timeout = 1e-12})
            local row = s:get{1}
            t.assert_equals(idx:tuple_pos(row), s.index.vec:tuple_pos(row))
            local iter_err = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
            for _, key in ipairs({{}, {vector}, {vector, vector}}) do
                t.assert_error_covers(iter_err, idx.select, idx, key,
                                      {iterator = 'NEIGHBOR', limit = 1})
            end
            for _, after in ipairs({row, row:totable()}) do
                t.assert_error_covers(iter_err, idx.pairs, idx, {vector},
                                      {iterator = 'NEIGHBOR', after = after})
            end
        end)
        rv:close()
    end)
end

g.test_read_view_search_filter = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_read_contract
        local e = require('experimental.embedding').new
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'bucket', type = 'unsigned', is_nullable = true}})
        s:insert{0, e({1, 0}), 1}
        s:replace{2, e({0, 1}), 2}
        local rv = box.read_view.open()
        s:drop()
        rv:with(function()
            local idx = rv.space.vector_read_contract.index.vec
            local vector = e({1, 0})
            local rows, pos, distances = idx:vector_search(vector, {
                limit = 1, with_distance = true, ef_search = 1,
                filter = {field = 'bucket', values = {2}},
            })
            t.assert_equals(rows, {{2, e({0, 1}), 2}})
            t.assert_equals(pos, nil)
            t.assert_equals(distances, {1})
            t.assert_equals(idx:vector_search(vector, {
                limit = 1, filter = {field = 'bucket', values = {}},
            }), {})
            rows, pos, distances = idx:vector_search(vector, {
                limit = 1024, with_distance = true,
            })
            t.assert_equals(rows, {{0, e({1, 0}), 1}, {1, e({1, 0})},
                                   {2, e({0, 1}), 2}})
            t.assert_equals(pos, nil)
            t.assert_equals(distances, {0, 0, 1})
        end)
        rv:close()
    end)
end

g.test_read_view_closed_during_search = function(cg)
    cg.server:exec(function()
        local vector = require('experimental.embedding').new({1, 0})
        local rv = box.read_view.open()
        local idx = rv.space.vector_read_contract.index.vec
        local opts = setmetatable({}, {__index = function(_, key)
            if key == 'limit' then
                rv:close()
                return 1
            end
        end})
        local closed = {code = box.error.READ_VIEW_CLOSED}
        t.assert_error_covers(closed, idx.vector_search, idx, vector, opts)
        t.assert_error_covers(closed, idx.vector_search, idx, vector,
                              {limit = 1})

        -- The view can also close while the C binding encodes the filter.
        rv = box.read_view.open()
        idx = rv.space.vector_read_contract.index.vec
        local values = setmetatable({}, {__serialize = function()
            rv:close()
            return {1}
        end})
        t.assert_error_covers(closed, box.internal.read_view.index_search,
                              idx, idx.id, vector, 1, 1, 0, 'id', values, false)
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
            local idx = rv.space.vector_read_contract.index.vec
            return idx:vector_search(e({1, 0}), {limit = 2})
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
                               distance = 'euclid', parts = {{2, 'embedding'}},
                               connectivity = 4, ef_construction = 4,
                               ef_search = 1})
        s:insert{1, e({0, 0})}
        s:insert{2, e({100, 0})}
        box.begin()
        for _ = 1, 2 do
            s:replace{1, e({1, 0})}
            s:replace{1, e({0, 0})}
        end
        box.commit()
        local expected = {{1, e({0, 0})}, {2, e({100, 0})}}
        t.assert_equals(s.index.vec:vector_search(e({0, 0}), {limit = 2}),
                        expected)
        local rv = box.read_view.open()
        local rows = rv:with(function()
            local idx = rv.space.vector_read_contract.index.vec
            return idx:vector_search(e({0, 0}), {limit = 2})
        end)
        rv:close()
        t.assert_equals(rows, expected)
    end)
end

g.test_read_view_embedding_search = function(cg)
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local s = box.space.vector_read_contract
        s:truncate()
        s.index.vec:drop()
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                              distance = 'euclid', unique = false,
                              parts = {{2, 'embedding'}}})
        for i = 1, 70 do s:insert{i, embedding.new({i, 0})} end
        local rv = box.read_view.open()
        s:delete{1}
        s:replace{2, embedding.new({100, 0})}
        helper.compact_and_wait(s.index.vec)
        s:drop()
        rv:with(function()
            local idx = rv.space.vector_read_contract.index.vec
            local unsupported = {code = box.error.UNSUPPORTED_INDEX_FEATURE}
            local vector = embedding.new({0, 0})
            t.assert_error_covers(unsupported, idx.pairs, idx, {vector},
                                  {iterator = 'NEIGHBOR'})
            local rows, _, distances = idx:vector_search(vector, {
                limit = 70, with_distance = true,
            })
            t.assert_equals(#rows, 70)
            for i, row in ipairs(rows) do
                t.assert_equals(row[1], i)
                t.assert_equals(distances[i], i)
                t.assert_equals(embedding.totable(row[2]), {i, 0})
            end
            t.assert_error_covers(unsupported, idx.count, idx)
            t.assert_error_covers(unsupported, idx.pairs, idx)
            t.assert_error_covers(unsupported, idx.select, idx, {},
                                  {iterator = 'ALL', limit = 1})
            t.assert_error_covers(unsupported, idx.count, idx, {{0, 0}},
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
