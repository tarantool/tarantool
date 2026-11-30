local server = require('luatest.server')
local t = require('luatest')

local g = t.group('memtx_vector_ddl')

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('vector_ddl')
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding'}})
        s:create_index('pk')
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.space.vector_ddl:drop()
    end)
end)

g.test_invalid_algorithm_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local function invalid(options, name, details)
            options.type = 'experimental.vector'
            t.assert_error_covers({name = name, details = details},
                                  s.create_index, s, 'vec', options)
        end
        for _, distance in ipairs({'unknown', 'euclid'}) do
            invalid({distance = distance}, 'WRONG_INDEX_OPTIONS',
                    "distance must be one of 'l2', 'cosine', or 'ip'")
        end
        invalid({algorithm = 'other'}, 'WRONG_INDEX_OPTIONS',
                'unknown VECTOR algorithm')
        invalid({opts = {unknown = 1}}, 'WRONG_INDEX_OPTIONS',
                'unknown HNSW option')
        for _, opts in ipairs({
            {m = 3}, {m = 65}, {m = 16, ef_construction = 15},
            {ef_construction = 8193}, {ef_search = 0}, {ef_search = 8193},
        }) do
            invalid({opts = opts}, 'MODIFY_INDEX',
                    'HNSW options are outside server bounds')
        end
    end)
end

g.test_rtree_rejects_vector_distance = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        t.assert_error_covers({
            name = 'WRONG_INDEX_OPTIONS',
            details = "distance must be either 'euclid' or 'manhattan'",
        }, s.create_index, s, 'spatial', {
            type = 'rtree', distance = 'l2', parts = {{3, 'array'}},
        })
    end)
end

g.test_non_string_distance = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local catalog = box.space._index
        local opts = {unique = false, distance = 4}
        local function check(kind, parts, details)
            t.assert_error_covers({name = 'WRONG_INDEX_OPTIONS',
                                   details = details}, catalog.insert, catalog,
                                  {s.id, 1, 'idx', kind, opts, parts})
        end
        check('rtree', {{2, 'array'}}, "'distance' must be enum")
        check('vector', {{1, 'embedding'}}, "'distance' must be a string")
    end)
end

g.test_vector_options_require_vector_index = function(cg)
    cg.server:exec(function()
        for _, engine in ipairs({'memtx', 'vinyl'}) do
            local s = box.schema.space.create('vector_options',
                                             {engine = engine})
            for _, opts in ipairs({
                {distance = 'l2'},
                {algorithm = 'hnsw'},
                {type = 'tree', opts = {}},
                {opts = {ef_search = 10}},
            }) do
                t.assert_error_covers({
                    name = 'MODIFY_INDEX',
                    details = 'VECTOR options require a VECTOR index',
                }, s.create_index, s, 'pk', opts)
            end
            if engine == 'vinyl' then
                s:create_index('pk')
                t.assert_error_covers({name = 'INDEX_TYPE'}, s.create_index,
                                      s, 'v', {type = 'experimental.vector',
                                               unique = false,
                                               parts = {{2, 'embedding'}}})
            end
            s:drop()
        end
    end)
end

g.test_alter_index_type = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('secondary', {unique = false})
        t.assert_error_covers({
            type = 'IllegalParams',
            message = "Use 'experimental.vector' to create a VECTOR index",
        }, idx.alter, idx, {type = 'VeCtOr', parts = {{2, 'embedding'}}})
    end)
end

g.test_non_embedding_parts_rejected = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        for _, kind in ipairs({'array', 'varbinary'}) do
            s:format({{name = 'id', type = 'unsigned'},
                      {name = 'vec', type = kind}})
            t.assert_error_covers({
                name = 'MODIFY_INDEX',
                details = 'Vector index field type must be EMBEDDING',
            }, s.create_index, s, 'vec', {type = 'experimental.vector',
                                          unique = false, parts = {{2, kind}}})
            t.assert_equals(s.index.vec, nil)
        end
    end)
end

g.test_vector_index_constraints = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local function invalid(options, name, err)
            options.type = 'experimental.vector'
            err.name = name
            t.assert_error_covers(err, s.create_index, s, 'vec', options)
        end
        for _, dimension in ipairs({0, 4097}) do
            invalid({dimension = dimension}, 'MODIFY_INDEX',
                    {details = 'Vector index dimension must be ' ..
                               'between 1 and 4096'})
        end
        invalid({unique = true}, 'MODIFY_INDEX',
                {details = 'Vector index can not be unique'})
        invalid({parts = {{1, 'unsigned'}, {2, 'embedding'}}}, 'MODIFY_INDEX',
                {details = 'Vector index key can not be multipart'})
        invalid({parts = {{field = 3, type = 'embedding', path = '[*]'}}},
                'MODIFY_INDEX', {details = 'Vector index cannot be multikey'})
        invalid({func = 'LUA', parts = {{1, 'embedding'}}}, 'MODIFY_INDEX',
                {details = 'Vector index can not use a function'})
        invalid({hint = true}, 'MODIFY_INDEX',
                {details = 'hint is only reasonable with memtx tree index'})
        invalid({covers = {3}}, 'UNSUPPORTED',
                {message = 'memtx does not support covering index'})
        invalid({aggregates = {{field = 1}}}, 'UNSUPPORTED',
                {message = "memtx does not support 'aggregates' option"})
        s.index.pk:drop()
        invalid({unique = true}, 'MODIFY_INDEX',
                {details = 'VECTOR must be a secondary index'})
    end)
end

g.test_vector_requires_experimental_prefix = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local err = {
            type = 'IllegalParams',
            message = "Use 'experimental.vector' to create a VECTOR index",
        }
        for _, type_name in ipairs({'vector', 'VeCtOr'}) do
            t.assert_error_covers(err, s.create_index, s, 'vec',
                                  {type = type_name})
        end
    end)
end
