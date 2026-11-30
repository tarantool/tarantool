local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {
        app_threads = 1, memtx_use_mvcc_engine = true,
    }})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

local function create_space(cg, pk_type)
    cg.server:exec(function(pk_type)
        local s = box.schema.space.create('vector_read_view')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'},
                  {name = 'payload', type = 'string'}})
        s:create_index('pk', {type = pk_type})
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                              distance = 'euclid', unique = false,
                              parts = {{2, 'embedding'}}})
    end, {pk_type})
end

g.after_each(function(cg)
    cg.server:exec(function()
        box.rollback()
        for _, rv in ipairs(box.read_view.list()) do
            if rv.name == 'vector_read_view' and rv.status == 'open' then
                rv:close()
            end
        end
        if box.space.vector_read_view then
            box.space.vector_read_view:drop()
        end
    end)
end)

g.test_read_view_with_hash_primary = function(cg)
    create_space(cg, 'hash')
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_read_view
        s:insert{1, embedding.new({1, 0}), 'committed'}
        box.begin()
        s:replace{1, embedding.new({2, 0}), 'pending'}
        local rv = box.read_view.open({name = 'vector_read_view'})
        box.rollback()
        rv:with(function()
            local idx = rv.space.vector_read_view.index.vec
            local vector = embedding.new({0, 0})
            local rows = idx:vector_search(vector, {limit = 1})
            t.assert_equals(rows, {{1, embedding.new({1, 0}), 'committed'}})
        end)
        rv:close()
    end)
end

g.test_cow_generations_and_limits = function(cg)
    create_space(cg, 'tree')
    cg.server:exec(function()
        local helper = require('test.box-luatest.memtx_vector_helper')
        local embedding = require('experimental.embedding')
        local debug_build = t.tarantool.is_debug_build()
        local s = box.space.vector_read_view
        local idx = s.index.vec
        for i = 1, 100 do s:insert{i, embedding.new({i, 0}), 'v1'} end
        local first = box.read_view.open({name = 'vector_read_view'})
        s:update({1}, {{'=', 3, 'v2'}})
        s:replace{2, embedding.new({200, 0}), 'v2'}
        local second = box.read_view.open({name = 'vector_read_view'})
        s:delete{3}
        helper.compact_and_wait(idx)
        s:replace{4, embedding.new({400, 0}), 'v3'}
        helper.compact_and_wait(idx)
        local stat = idx:stat().memory
        t.assert_gt(stat.read_views, 0)
        -- The views share unchanged keys and pin the old values of 2, 3, 4.
        local vector_size = 2 * 4
        t.assert_equals(stat.vectors, (s:len() + 3) * vector_size)
        if debug_build then
            for _, fail_at in ipairs({0, 1}) do
                box.error.injection.set('ERRINJ_VECTOR_ALLOC', fail_at)
                local ok, err = pcall(box.read_view.open)
                box.error.injection.set('ERRINJ_VECTOR_ALLOC', -1)
                t.assert_not(ok)
                t.assert_equals(err.type, 'OutOfMemory')
                t.assert_equals(idx:stat().memory.read_views, stat.read_views)
            end
        end
        local current = stat.graph + stat.vectors + stat.lookup
        t.assert_equals(stat.total, current + stat.transient + stat.read_views)
        t.assert_equals(idx:bsize(), stat.total)
        local vector = embedding.new({0, 0})
        first:with(function()
            local rv_idx = first.space.vector_read_view.index.vec
            local rows = rv_idx:vector_search(vector, {limit = 4})
            t.assert_equals({rows[1][1], rows[2][1], rows[3][1], rows[4][1]},
                            {1, 2, 3, 4})
            t.assert_equals(rows[1][3], 'v1')
            t.assert_equals(rv_idx:vector_search(vector, {limit = 0}), {})
            local fiber = require('fiber')
            for _, limit in ipairs({0, 1}) do
                local opts = {limit = limit}
                fiber.set_slice(0)
                -- Wait for the low-resolution fiber clock to tick.
                while pcall(fiber.check_slice) do end
                local ok, err = pcall(rv_idx.vector_search, rv_idx, vector,
                                      opts)
                fiber.set_slice(1)
                t.assert_not(ok)
                t.assert_equals(err.type, 'FiberSliceIsExceeded')
            end
            if debug_build then
                box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', 1)
                local ok, err = pcall(rv_idx.vector_search, rv_idx, vector,
                                      {limit = 1})
                box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', -1)
                t.assert_not(ok)
                t.assert_equals(err.code, box.error.VECTOR_WORK_LIMIT)
            end
        end)
        first:close()
        second:with(function()
            local rv_idx = second.space.vector_read_view.index.vec
            local rows = rv_idx:vector_search(vector, {limit = 4})
            t.assert_equals({rows[1][1], rows[2][1], rows[3][1], rows[4][1]},
                            {1, 3, 4, 5})
            t.assert_equals(rows[1][3], 'v2')
        end)
        -- Let the retired generation's GC time slice expire.
        local fiber = require('fiber')
        fiber.sleep(0.005)
        local self = fiber.self()
        local csw = self:csw()
        second:close()
        t.assert_equals(self:csw(), csw)
        t.assert_equals(idx:stat().memory.read_views, 0)
        box.internal.memtx_tx_gc(1000)
        helper.compact_and_wait(idx)
        t.assert_equals(idx:stat().memory.vectors, s:len() * vector_size)
        t.assert_equals(idx:vector_search(vector, {limit = 1})[1][3], 'v2')
    end)
end

g.test_read_view_key_parts = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.schema.space.create('vector_read_view')
        s:format({{name = 'bucket', type = 'unsigned'},
                  {name = 'data', type = 'map'},
                  {name = 'name', type = 'string'}})
        s:create_index('pk', {parts = {
            {1, 'unsigned'}, {3, 'string', collation = 'unicode_ci'},
        }})
        s:create_index('vec', {type = 'experimental.vector',
                               distance = 'cosine',
                               parts = {{field = 2, type = 'embedding',
                                         path = 'embedding'}}})
        local data = {embedding = e({1, 0}), payload = string.rep('x', 65536)}
        local a = s:insert{1, data, 'a'}
        local b = s:insert{1, {embedding = e({1, 0})}, 'B'}
        local c = s:insert{0, {embedding = e({1, 0})}, 'c'}
        local rv = box.read_view.open({name = 'vector_read_view'})
        s:replace{1, {embedding = e({0, 1})}, 'A'}
        s:delete{0, 'C'}
        s:drop()
        local ret = require('threads').eval('app', [[
            local rv = box.read_view.open({id = ...})
            local rows = rv:with(function()
                local idx = rv.space.vector_read_view.index.vec
                local vector = require('experimental.embedding').new({1, 0})
                return idx:vector_search(vector, {
                    limit = 3, filter = {field = 'bucket', values = {1, 0}},
                })
            end)
            rv:close()
            return rows
        ]], {rv.id})
        t.assert_equals(ret[1][1], {c, a, b})
        rv:close()
    end)
end
