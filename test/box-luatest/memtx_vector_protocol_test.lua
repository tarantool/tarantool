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
