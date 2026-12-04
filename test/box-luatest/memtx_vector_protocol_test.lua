local server = require('luatest.server')
local t = require('luatest')

local g = t.group(nil, {{disable_ffi = false}, {disable_ffi = true}})

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
    cg.server:exec(function(disable_ffi)
        local embedding = require('experimental.embedding')
        if disable_ffi then
            local ffi = require('ffi')
            ffi.cdef('void box_read_ffi_disable(void);')
            ffi.C.box_read_ffi_disable()
        end
        local s = box.schema.space.create('vector_protocol')
        s:create_index('pk')
        s:create_index('vec', {type = 'vector', dimension = 2, distance = 'l2',
                              unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
    end, {cg.params.disable_ffi})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_local_select = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local idx = box.space.vector_protocol.index.vec
        local opts = {iterator = 'neighbor', limit = 1}
        t.assert_equals(idx:select({{1, 0}}, opts),
                        {{1, embedding.new({1, 0})}})
        t.assert_equals(idx:select({{1, 0}}, {
            iterator = 'neighbor', limit = 0,
        }), {})
        t.assert_equals(#idx:select({{1, 0}}, {
            iterator = box.index.NEIGHBOR, limit = 1024,
        }), 2)
        for _, limit in ipairs({-1, 0.5, 0/0, math.huge, '1', 2^32}) do
            t.assert_error_covers({type = 'IllegalParams'},
                                  idx.select, idx, {{1, 0}},
                                  {iterator = 'neighbor', limit = limit})
        end
        t.assert_error_covers({code = box.error.UNSUPPORTED},
                              idx.select, idx, {{1, 0}},
                              {iterator = 'neighbor', limit = 1025})
        for _, key in ipairs({{}, {1, 0}, {{1, 0}, {0, 1}}}) do
            t.assert_error_covers({code = box.error.EXACT_MATCH,
                                   expected = 1, actual = #key},
                                  idx.select, idx, key, opts)
        end
        t.assert_error_covers({
            type = 'IllegalParams',
            message = 'VECTOR index expects 2 coordinates, got 1',
        }, idx.select, idx, {{1}}, opts)
        for _, key in ipairs({{{'x', 0}}, {{0/0, 0}}}) do
            t.assert_error_covers({type = 'IllegalParams'},
                                  idx.select, idx, key, opts)
        end
        for _, extra in ipairs({{offset = 0}, {after = ''},
                                {fetch_pos = false}, {with_distance = true},
                                {timeout = 1}, {filter = {}}, {opts = {}}}) do
            extra.iterator, extra.limit = 'neighbor', 1
            t.assert_error_covers({code = box.error.UNSUPPORTED},
                                  idx.select, idx, {{1, 0}}, extra)
        end
        t.assert_error_covers({code = box.error.UNSUPPORTED},
                              idx.select, idx, {{1, 0}},
                              {iterator = 'neighbor'})
    end)
end

g.test_select_reads_options_once = function(cg)
    local function check(idx)
        idx = idx or box.space.vector_protocol.index.vec
        local reads = {limit = 0, iterator = 0}
        local opts = setmetatable({}, {__index = function(_, k)
            if k == 'limit' or k == 'iterator' then
                reads[k] = reads[k] + 1
                if k == 'limit' then return reads[k] end
                return 'neighbor'
            end
        end})
        t.assert_equals(#idx:select({{1, 0}}, opts), 1)
        t.assert_equals(reads, {limit = 1, iterator = 1})
    end
    local s = cg.server.net_box.space.vector_protocol
    check(s.index.vec)
    local conn = require('net.box').connect(cg.server.net_box_uri,
                                            {fetch_schema = false})
    check(conn.space[s.id].index[s.index.vec.id])
    conn:close()
    cg.server:exec(check)
end

g.test_cosine_query_validation = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.schema.space.create('cosine_query')
        s:create_index('pk')
        local idx = s:create_index('vec', {
            type = 'vector', distance = 'cosine',
        })
        s:insert{1, e({1, 0})}
        local function check(index)
            for _, limit in ipairs({0, 1}) do
                local opts = {iterator = 'neighbor', limit = limit}
                for _, query in ipairs({{0, 0}, e({0, 0})}) do
                    t.assert_error_covers({
                        type = 'IllegalParams',
                        message = 'Cosine distance requires a finite, ' ..
                                  'nonzero vector',
                    }, index.select, index, {query}, opts)
                end
            end
        end
        check(idx)
        local rv = box.read_view.open()
        rv:with(function() check(rv.space.cosine_query.index.vec) end)
        rv:close()
        s:drop()
    end)
end

local function check_network_select(idx)
    local embedding = require('experimental.embedding')
    local key = {{1, 0}}
    local opts = {iterator = 'neighbor', limit = 1, timeout = 10,
                  offset = 0, fetch_pos = false}
    t.assert_equals(idx:select(key, opts), {{1, embedding.new({1, 0})}})
    t.assert_error_covers({code = box.error.EXACT_MATCH, actual = 2},
                          idx.select, idx, {1, 0}, opts)
    opts.is_async = true
    local future = idx:select({{0, 1}}, opts)
    t.assert_equals(future:wait_result(10), {{2, embedding.new({0, 1})}})
    opts.limit = 1025
    future = idx:select(key, opts)
    local rows, err = future:wait_result(10)
    t.assert_equals(rows, nil)
    t.assert_equals(err.code, box.error.UNSUPPORTED)
    for _, invalid in ipairs({
        {iterator = 'neighbor'},
        {iterator = 'EQ', limit = 1},
        {iterator = 'neighbor', limit = 1, offset = 1},
        {iterator = 'neighbor', limit = 1, after = 'pos'},
        {iterator = 'neighbor', limit = 1, after = {1, embedding.new({1, 0})}},
        {iterator = 'neighbor', limit = 1, fetch_pos = true},
    }) do
        t.assert_error_covers({code = box.error.UNSUPPORTED},
                              idx.select, idx, key, invalid)
    end
    for name, value in pairs({with_distance = true, filter = {},
                              opts = {ef_search = 32}}) do
        local invalid = {iterator = 'neighbor', limit = 1, [name] = value}
        t.assert_error_covers({type = 'IllegalParams',
                               message = "unexpected option '" .. name .. "'"},
                              idx.select, idx, key, invalid)
    end
end

g.test_network_select = function(cg)
    local space = cg.server.net_box.space.vector_protocol
    check_network_select(space.index.vec)
    local conn = require('net.box').connect(cg.server.net_box_uri,
                                            {fetch_schema = false})
    check_network_select(conn.space[space.id].index[space.index.vec.id])
    conn:close()
end

g.test_search_contract = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local idx = box.space.vector_protocol.index.vec
        local tuples, _, distances = idx:search({1, 0}, {
            limit = 2, with_distance = true,
        })
        t.assert_equals(tuples, {{1, embedding.new({1, 0})},
                                 {2, embedding.new({0, 1})}})
        t.assert_equals(distances, {0, 2})
        tuples, _, distances = idx:search({1, 0}, {limit = 1})
        t.assert_equals(tuples, {{1, embedding.new({1, 0})}})
        t.assert_equals(distances, nil)
        t.assert_equals(select('#', idx:search({1, 0}, {limit = 1})), 1)
        local empty = {limit = 0, with_distance = true}
        t.assert_equals(select('#', idx:search({1, 0}, empty)), 3)
        local rows, pos, empty_distances = idx:search({1, 0}, empty)
        t.assert_equals(rows, {})
        t.assert_equals(pos, nil)
        t.assert_equals(empty_distances, {})
        for _, query in ipairs({{}, {1}, {{1, 0}}, {'x', 0},
                                {a = 1}, {1, 0/0}, {1, 0, 2}}) do
            t.assert_error_covers({type = 'IllegalParams'},
                                  idx.search, idx, query, {limit = 1})
        end
        t.assert_error_covers({code = box.error.UNSUPPORTED},
            box.space.vector_protocol.index.pk.search,
            box.space.vector_protocol.index.pk, {1, 0}, {limit = 1})
    end)
end
