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
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'euclid', unique = false,
                               parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({0, 1})}
        rawset(_G, 'vector_search', function(vector, opts)
            return s.index.vec:vector_search(vector, opts)
        end)
    end, {cg.params.disable_ffi})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_local_select_is_unsupported = function(cg)
    cg.server:exec(function()
        local idx = box.space.vector_protocol.index.vec
        for _, limit in ipairs({0, 1}) do
            t.assert_error_covers({code = box.error.UNSUPPORTED_INDEX_FEATURE},
                                  idx.select, idx, {{1, 0}},
                                  {iterator = 'neighbor', limit = limit})
        end
    end)
end

g.test_cosine_query_validation = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.schema.space.create('cosine_query')
        s:create_index('pk')
        local idx = s:create_index('vec', {
            type = 'experimental.vector', distance = 'cosine',
        })
        s:insert{1, e({1, 0})}
        local function check(index)
            for _, limit in ipairs({0, 1}) do
                t.assert_error_covers({
                    type = 'IllegalParams',
                    message = 'Cosine distance requires a finite, ' ..
                              'nonzero vector',
                }, index.vector_search, index, e({0, 0}), {limit = limit})
            end
        end
        check(idx)
        local rv = box.read_view.open()
        rv:with(function()
            check(rv.space.cosine_query.index.vec)
        end)
        rv:close()
        s:drop()
    end)
end

g.test_network_search = function(cg)
    local embedding = require('experimental.embedding')
    local function check(conn, idx)
        local query = embedding.new({1, 0})
        for _, limit in ipairs({0, 1}) do
            t.assert_error_covers({code = box.error.UNSUPPORTED_INDEX_FEATURE},
                                  idx.select, idx, {query},
                                  {iterator = 'neighbor', limit = limit})
        end
        local rows = conn:call('vector_search', {query, {limit = 1}})
        t.assert_equals(rows, {{1, query}})
    end
    local space = cg.server.net_box.space.vector_protocol
    check(cg.server.net_box, space.index.vec)
    local conn = require('net.box').connect(cg.server.net_box_uri,
                                            {fetch_schema = false})
    check(conn, conn.space[space.id].index[space.index.vec.id])
    conn:close()
end

g.test_search_contract = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local idx = box.space.vector_protocol.index.vec
        local vector = embedding.new({1, 0})
        local tuples, _, distances = idx:vector_search(vector, {
            limit = 2, with_distance = true,
        })
        t.assert_equals(tuples, {{1, embedding.new({1, 0})},
                                 {2, embedding.new({0, 1})}})
        t.assert_equals(distances, {0, math.sqrt(2)})
        tuples, _, distances = idx:vector_search(vector, {limit = 1})
        t.assert_equals(tuples, {{1, embedding.new({1, 0})}})
        t.assert_equals(distances, nil)
        t.assert_equals(select('#', idx:vector_search(vector, {limit = 1})), 1)
        local empty = {limit = 0, with_distance = true}
        t.assert_equals(select('#', idx:vector_search(vector, empty)), 3)
        local rows, pos, empty_distances = idx:vector_search(vector, empty)
        t.assert_equals(rows, {})
        t.assert_equals(pos, nil)
        t.assert_equals(empty_distances, {})
        t.assert_error_covers({type = 'IllegalParams'}, idx.vector_search, idx,
                              embedding.new({1}), empty)
        for _, limit in ipairs({-1, 0.5, 0/0, math.huge, '1', 2^32}) do
            t.assert_error_covers({type = 'IllegalParams'},
                                  idx.vector_search, idx, vector,
                                  {limit = limit})
        end
        t.assert_error_covers({
            type = 'IllegalParams', message = 'Expected an embedding',
        }, idx.vector_search, idx, {1, 0}, {limit = 1})
        t.assert_error_covers({code = box.error.UNSUPPORTED},
            box.space.vector_protocol.index.pk.vector_search,
            box.space.vector_protocol.index.pk, vector, {limit = 1})
    end)
end
