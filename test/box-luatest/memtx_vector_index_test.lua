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

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('t')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('v', {type = 'experimental.vector', dimension = 3,
                             unique = false, parts = {{2, 'embedding'}}})
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if box.space.t ~= nil then
            box.space.t:drop()
        end
    end)
end)

g.test_search_returns_nearest_first = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.t
        local t1 = s:insert{1, embedding.new({1, 0, 0})}
        local t2 = s:insert{2, embedding.new({0.9, 0.1, 0})}
        -- Equidistant rows use primary-key order even at the limit.
        local t4 = s:insert{4, embedding.new({0, 0, 1})}
        local t3 = s:insert{3, embedding.new({0, 1, 0})}
        local key = embedding.new({1, 0, 0})
        local opts = {limit = 4}
        t.assert_equals(s.index.v:vector_search(key, opts), {t1, t2, t3, t4})
        opts.limit = 3
        t.assert_equals(s.index.v:vector_search(key, opts), {t1, t2, t3})
        t.assert_gt(s.index.v:bsize(), 0)
    end)
end

g.test_delete_and_update_are_visible = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.t
        local t1 = s:insert{1, embedding.new({1, 0, 0})}
        s:insert{2, embedding.new({0.9, 0.1, 0})}
        local t3 = s:insert{3, embedding.new({0, 1, 0})}

        s:delete{2}
        local opts = {limit = 3}
        t.assert_equals(s.index.v:vector_search(t1[2], opts), {t1, t3})

        t3 = s:replace{3, embedding.new({0, 0, 1})}
        opts.limit = 1
        t.assert_equals(s.index.v:vector_search(t3[2], opts), {t3})
    end)
end

g.test_invalid_replace_preserves_old_vector = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.t
        local vector = embedding.new({1, 0, 0})
        s:insert{1, vector}
        local ok = pcall(function() s:replace{1, embedding.new({1, 0})} end)
        t.assert_equals(ok, false)
        t.assert_equals(s:get{1}:totable(), {1, vector})
        local found = s.index.v:vector_search(vector, {limit = 2})
        t.assert_equals(found, {s:get{1}})
    end)
end

g.test_invalid_cosine_query_with_zero_limit = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local idx = box.space.t.index.v
        local opts = {limit = 0}
        t.assert_error_covers({type = 'IllegalParams'},
                              idx.vector_search, idx,
                              embedding.new({0, 0, 0}), opts)
        t.assert_error_covers({
            type = 'IllegalParams',
            message = 'Expected an embedding',
        }, idx.vector_search, idx, require('uuid').new(), opts)
    end)
end

g.test_search_observes_fiber_slice = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local fiber = require('fiber')
        local s = box.space.t
        local vector = embedding.new({1, 0, 0})
        s:insert{1, vector}
        local timeouts = s.index.v:stat().search.timeouts
        fiber.set_slice(0)
        local ok, err = pcall(function()
            return s.index.v:vector_search(vector, {limit = 1})
        end)
        fiber.set_slice(1)
        t.assert_equals(ok, false)
        t.assert_str_contains(tostring(err), 'fiber slice is exceeded')
        t.assert_equals(s.index.v:stat().search.timeouts, timeouts)
        local found = s.index.v:vector_search(vector, {limit = 1})
        t.assert_equals({#found, found[1][1]}, {1, 1})
    end)
end

g.test_unsupported_iterators_are_reported = function(cg)
    cg.server:exec(function()
        local v = box.space.t.index.v
        t.assert_error_covers({code = box.error.UNSUPPORTED_INDEX_FEATURE},
                              function() v:select() end)
        for _, iterator in ipairs({'GT', 'EQ'}) do
            t.assert_error_covers({code = box.error.UNSUPPORTED_INDEX_FEATURE},
                function()
                    v:select({{1, 0, 0}}, {iterator = iterator, limit = 1})
                end)
        end
    end)
end

g.test_index_grows_past_its_initial_reserve = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.t
        for i = 1, 500 do
            s:insert{i, embedding.new({i / 500, 1 - i / 500, 0})}
        end
        local vector = embedding.new({1, 0, 0})
        t.assert_equals(#s.index.v:vector_search(vector, {limit = 500}), 500)
    end)
end

g.test_index_is_rebuilt_on_recovery = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.t
        s:insert{1, embedding.new({1, 0, 0})}
        s:insert{2, embedding.new({0, 1, 0})}
        box.snapshot()
    end)
    cg.server:restart()
    cg.server:exec(function()
        local v = box.space.t.index.v
        local embedding = require('experimental.embedding')
        local vector = embedding.new({1, 0, 0})
        t.assert_equals(v:vector_search(vector, {limit = 3}), {
            {1, vector}, {2, embedding.new({0, 1, 0})},
        })
    end)
end

g.test_vectors_of_an_embedding_size = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.schema.space.create('emb')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
        s:create_index('v', {type = 'experimental.vector', dimension = 1536,
                             unique = false, parts = {{2, 'embedding'}}})
        local function vector(shift)
            local vec = {}
            for i = 1, 1536 do
                vec[i] = ((i + shift) % 11) / 11
            end
            return embedding.new(vec)
        end
        s:insert{1, vector(0)}
        s:insert{2, vector(5)}
        local found = s.index.v:vector_search(vector(0), {limit = 1})
        t.assert_equals({#found, found[1][1]}, {1, 1})
        s:drop()
    end)
end
