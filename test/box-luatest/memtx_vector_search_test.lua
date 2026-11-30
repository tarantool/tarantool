local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

local function create_space(name)
    local s = box.schema.space.create(name)
    s:format({{name = 'id', type = 'unsigned'},
              {name = 'vector', type = 'embedding'},
              {name = 'bucket_id', type = 'unsigned', is_nullable = true}})
    s:create_index('pk')
    s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                           distance = 'euclid',
                           unique = false, parts = {{2, 'embedding'}}})
end

g.before_each(function(cg)
    cg.server:exec(create_space, {'vector_search'})
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.schema.user.drop('vector_reader', {if_exists = true})
        box.space.vector_search:drop()
    end)
end)

g.test_limits_and_distance = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_search
        for i = 1, 1050 do
            s:insert{i, embedding.new({i / 10000, 0}), i % 20}
        end
    end)
    -- Give each search its own request fiber slice under runner load.
    for _, limit in ipairs({32, 33, 1024}) do
        cg.server:exec(function(k)
            local idx = box.space.vector_search.index.vec
            local vector = require('experimental.embedding').new({0, 0})
            local rows, _, distances = idx:vector_search(vector, {
                limit = k,
                with_distance = true,
            })
            t.assert_equals(#rows, k)
            t.assert_equals(#distances, k)
            for j, row in ipairs(rows) do
                t.assert(box.tuple.is(row))
                t.assert_ge(distances[j], 0)
                if j > 1 then
                    t.assert_lt(rows[j - 1][1], row[1])
                    t.assert_le(distances[j - 1], distances[j])
                end
            end
        end, {limit})
    end
end

g.test_search_reads_options_once = function(cg)
    cg.server:exec(function()
        local function once(values)
            return setmetatable({}, {__index = function(_, key)
                local value = values[key]
                values[key] = nil
                return value
            end})
        end
        local s = box.space.vector_search
        local e = require('experimental.embedding').new
        local row = s:insert{1, e({1, 0}), 4}
        local opts = once({
            limit = 1, with_distance = true, ef_search = 1,
            filter = once({field = 'bucket_id', values = {4}}),
        })
        local rows, pos, distances = s.index.vec:vector_search(e({0, 0}), opts)
        t.assert_equals(rows, {row})
        t.assert_equals(pos, nil)
        t.assert_equals(distances, {1})
    end)
end

g.test_filter_before_limit = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_search
        for i = 1, 80 do
            s:insert{i, embedding.new({i / 1000, 0}), i % 2}
        end
        local idx = s.index.vec
        local vector = embedding.new({0, 0})
        local rows = idx:vector_search(vector, {
            limit = 32,
            filter = {field = 'bucket_id', values = {1}},
        })
        t.assert_equals(#rows, 32)
        for i, row in ipairs(rows) do
            t.assert_equals(row[3], 1)
            if i > 1 then
                t.assert_lt(rows[i - 1][1], row[1])
            end
        end
        local empty = {limit = 10, filter = {field = 'bucket_id', values = {}}}
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', 1)
        end
        local ok, result = pcall(idx.vector_search, idx, vector, empty)
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', -1)
        end
        t.assert(ok, result)
        t.assert_equals(result, {})
        t.assert_error_covers({type = 'IllegalParams'},
                              idx.vector_search, idx, embedding.new({0}), empty)
    end)
end

g.test_filter_values_and_distances = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_search
        s:insert{1, e({1, 0})}
        s:insert{2, e({2, 0}), box.NULL}
        s:insert{3, e({3, 0}), 1}
        s:insert{4, e({4, 0}), 2}
        s:insert{5, e({5, 0}), 3}
        local vector = e({0, 0})
        local rows, pos, distances = s.index.vec:vector_search(vector, {
            limit = 4, with_distance = true, ef_search = 1,
            filter = {field = 'bucket_id', values = {3, 1, 3}},
        })
        t.assert_equals(rows, {s:get{3}, s:get{5}})
        t.assert_equals(pos, nil)
        t.assert_equals(distances, {3, 5})

        local mt = {__serialize = function() return {2, 0} end}
        rows, pos, distances = s.index.vec:vector_search(vector, {
            limit = 1, with_distance = true,
            filter = {field = 'bucket_id', values = setmetatable({3}, mt)},
        })
        t.assert_equals(rows, {s:get{5}})
        t.assert_equals(pos, nil)
        t.assert_equals(distances, {5})
    end)
end

g.test_filter_value_limit = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_search
        local e = require('experimental.embedding').new
        local vector = e({0, 0})
        local row = s:insert{1, vector, 65536}
        local values = {}
        for i = 1, 65536 do values[i] = i end
        local filter = {field = 'bucket_id', values = values}
        local opts = {limit = 1, filter = filter}
        local idx = s.index.vec
        t.assert_equals(idx:vector_search(vector, opts), {row})
        opts.timeout = 1e-12
        t.assert_error_covers({code = box.error.TIMEOUT},
                              idx.vector_search, idx, vector, opts)
        opts.timeout = nil
        values[65537] = 65537
        t.assert_error_covers({type = 'IllegalParams'},
                              idx.vector_search, idx, vector, opts)
    end)
end

g.test_search_statistics_and_access = function(cg)
    cg.server:exec(function()
        local idx = box.space.vector_search.index.vec
        local vector = require('experimental.embedding').new({0, 0})
        local before = box.stat().SELECT.total
        idx:vector_search(vector, {limit = 0})
        t.assert_equals(box.stat().SELECT.total, before + 1)
        box.schema.user.create('vector_reader')
        box.session.su('vector_reader', function()
            local err = {code = box.error.ACCESS_DENIED}
            t.assert_error_covers(err, idx.vector_search, idx, vector,
                                  {limit = 0})
            t.assert_error_covers(err, idx.vector_search, idx, vector, {
                limit = 1, filter = {field = 'missing', values = {}},
            })
        end)
    end)
end

g.test_invalid_options = function(cg)
    cg.server:exec(function()
        local idx = box.space.vector_search.index.vec
        local vector = require('experimental.embedding').new({0, 0})
        for _, opts in ipairs({{}, {limit = 1025}}) do
            t.assert_error_covers({code = box.error.UNSUPPORTED},
                                  idx.vector_search, idx, vector, opts)
        end
        local bad = {
            {limit = 1, iterator = 'neighbor'},
            {limit = -1},
            {limit = 1.5},
            {limit = 1, with_distance = 'yes'},
            {limit = 1, timeout = 31},
            {limit = 1, timeout = false},
            {limit = 1, unknown = true},
            {limit = 1, ef_search = false},
            {limit = 1, ef_search = 1.5},
            {limit = 1, ef_search = 0/0},
            {limit = 1, ef_search = 2^32},
            {limit = 1, ef_search = 0},
            {limit = 1, ef_search = 8193},
            {limit = 1, filter = {field = 'missing', values = {1}}},
            {limit = 1, filter = {field = 'bucket_id', values = {a = 1}}},
            {limit = 1, filter = {field = 'bucket_id', values = {[2] = 1}}},
            {limit = 1,
             filter = {field = 'vector', values = {1}}},
            {limit = 1,
             filter = {field = 'bucket_id', values = {-1}}},
        }
        for _, opts in ipairs(bad) do
            t.assert_error_covers({type = 'IllegalParams'},
                                  idx.vector_search, idx, vector, opts)
        end
    end)
end

g.test_internal_search_arguments = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_search
        local vector = require('experimental.embedding').new({0, 0})
        local row = s:insert{1, vector, 1}
        local args = {s.id, s.index.vec.id, vector, 1, 1, 0, 'bucket_id', {1},
                      false}
        local search = box.internal.vector_search
        t.assert_equals(search(unpack(args)), {row})
        for pos = 1, 6 do
            local saved = args[pos]
            args[pos] = pos == 3 and {vector} or false
            t.assert_error_msg_contains('Invalid VECTOR search arguments',
                                        search, unpack(args))
            args[pos] = saved
        end
        args[8] = {invalid = true}
        t.assert_error_covers({code = box.error.TUPLE_NOT_ARRAY},
                              search, unpack(args))
    end)
end

g.test_equal_distance_and_unsigned_filter = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_search
        local value = tonumber64('18446744073709551615')
        local large = tonumber64('18446744073709551613')
        local smaller = tonumber64('18446744073709551611')
        s:insert{large, embedding.new({1, 0}), value}
        s:insert{smaller, embedding.new({1, 0}), value}
        s:insert{2, embedding.new({1, 0}), 1}
        local vector = embedding.new({1, 0})
        local rows, _, distances = s.index.vec:vector_search(vector, {
            limit = 3, with_distance = true,
            filter = {field = 'bucket_id', values = {value}},
        })
        t.assert_equals(rows, {s:get{smaller}, s:get{large}})
        t.assert_equals(distances, {0, 0})
    end)
end

g.test_composite_primary_key_tiebreak = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.schema.space.create('vec_composite')
        s:format({{name = 'a', type = 'unsigned'},
                  {name = 'b', type = 'string'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk', {parts = {{1, 'unsigned'},
                                         {2, 'string'}}})
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'euclid', unique = false,
                               parts = {{3, 'embedding'}}})
        local vector = embedding.new({1, 0})
        local b = s:insert{1, 'b', vector}
        local z = s:insert{0, 'z', vector}
        local a = s:insert{1, 'a', vector}
        local idx = s.index.vec
        t.assert_equals(idx:vector_search(vector, {limit = 3}), {z, a, b})
        t.assert_equals(idx:vector_search(vector, {limit = 2}), {z, a})
        s:drop()
    end)
end

g.test_timeout_and_generic_iterator_rejection = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_search
        s:insert{1, embedding.new({1, 0}), 1}
        local idx = s.index.vec
        t.assert_error_covers({code = box.error.TIMEOUT},
                              idx.vector_search, idx, embedding.new({1, 0}),
                              {limit = 1, timeout = 1e-12})
        t.assert_error_covers({code = box.error.UNSUPPORTED_INDEX_FEATURE},
                              idx.pairs, idx, {{1, 0}}, {iterator = 'neighbor'})
    end)
end

g.test_work_limit = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_search
        s:insert{1, embedding.new({1, 0}), 1}
        box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', 1)
        local ok, err = pcall(function()
            return s.index.vec:vector_search(embedding.new({1, 0}), {
                limit = 1,
            })
        end)
        box.error.injection.set('ERRINJ_VECTOR_WORK_LIMIT', -1)
        t.assert_equals(ok, false)
        t.assert_equals(err.code, box.error.VECTOR_WORK_LIMIT)
    end)
end
