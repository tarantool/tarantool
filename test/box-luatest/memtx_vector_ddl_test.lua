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

g.test_distance_and_catalog_options = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_ddl
        local options = {type = 'vector', dimension = 2,
                         distance = 'l2', algorithm = 'hnsw',
                         opts = {m = 8, ef_construction = 32,
                                 ef_search = 16},
                         unique = false, parts = {{2, 'embedding'}}}
        s:create_index('vec', options)
        local stored = box.space._index:get{s.id, 1}[5]
        t.assert_equals(stored.distance, 'l2')
        t.assert_equals(stored.algorithm, 'hnsw')
        t.assert_equals(stored.opts, options.opts)
        s:insert{1, embedding.new({10, 0})}
        s:insert{2, embedding.new({1, 1})}
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        2)
        options.distance = 'cosine'
        local cosine = s:create_index('cosine', options)
        t.assert_equals(cosine:stat().config.distance, 'cosine')
        t.assert_equals(cosine:select({{1, 0}}, {
            iterator = 'neighbor', limit = 1,
        })[1][1], 1)
    end)
end

g.test_invalid_algorithm_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local function invalid(options, name, details)
            options.type = 'vector'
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

g.test_alter_updates_index_fields = function(cg)
    cg.server:exec(function()
        local idx = box.space.vector_ddl:create_index('secondary', {
            type = 'tree', parts = {{3, 'unsigned'}}, unique = false,
        })
        idx:alter{type = 'rtree', distance = 'MaNhAtTaN',
                  parts = {{3, 'array'}}}
        t.assert_equals(idx.dimension, 2)
        t.assert_equals(idx.unique, nil)
        idx:alter{type = 'tree', parts = {{3, 'unsigned'}}}
        t.assert_equals(idx.unique, false)
        t.assert_equals(idx.dimension, nil)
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
                                      s, 'v', {type = 'vector', unique = false,
                                               parts = {{2, 'embedding'}}})
            end
            s:drop()
        end
    end)
end

g.test_alter_to_vector_is_unsupported = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('secondary', {unique = false})
        local err = {name = 'UNSUPPORTED',
                     message = 'VECTOR index does not support alter'}
        t.assert_error_covers(err, idx.alter, idx,
                              {type = 'VeCtOr', parts = {{2, 'embedding'}}})
        local catalog = box.space._index
        local def = catalog:get{s.id, idx.id}
        t.assert_error_covers(err, catalog.update, catalog, {s.id, idx.id},
                              {{'=', 4, 'VECTOR'}})
        t.assert_equals(catalog:get{s.id, idx.id}, def)
    end)
end

g.test_catalog_recovery = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_ddl
        s:create_index('vec', {type = 'vector', dimension = 2,
                               distance = 'ip', algorithm = 'hnsw',
                               opts = {m = 12, ef_construction = 48,
                                       ef_search = 24},
                               unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({10, 0})}
        box.snapshot()
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local opts = box.space._index:get{s.id, 1}[5]
        t.assert_equals(opts.distance, 'ip')
        t.assert_equals(s.index.vec:stat().config.distance, opts.distance)
        t.assert_equals(opts.opts.m, 12)
        t.assert_equals(opts.opts.ef_construction, 48)
        t.assert_equals(opts.opts.ef_search, 24)
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        2)
    end)
end

g.test_path_and_nullable = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_ddl
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'map'}})
        local parts = {{field = 2, type = 'embedding', path = 'embedding'}}
        s:create_index('vec', {type = 'vector', dimension = 2,
                               unique = false, parts = parts})
        s:insert{1, {embedding = embedding.new({1, 0})}}
        t.assert_equals(s.index.vec:select({{1, 0}},
                                           {iterator = 'neighbor',
                                            limit = 1})[1][1],
                        1)
        s.index.vec:drop()
        parts[1].is_nullable = true
        t.assert_equals(pcall(function()
            s:create_index('vec', {type = 'vector', dimension = 2,
                                   unique = false, parts = parts})
        end), false)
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
            }, s.create_index, s, 'vec', {type = 'vector', unique = false,
                                          parts = {{2, kind}}})
            t.assert_equals(s.index.vec, nil)
        end
    end)
end

g.test_vector_index_constraints = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local function invalid(options, name, err)
            options.type = 'vector'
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

g.test_vector_defaults = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {type = 'VeCtOr', opts = {}})
        t.assert_equals(idx.dimension, 2)
        t.assert_equals(idx.parts[1].fieldno, 2)
        t.assert_equals(idx.parts[1].type, 'embedding')
    end)
end

g.test_vector_alter_is_unsupported = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {type = 'vector'})
        local err = {name = 'UNSUPPORTED',
                     message = 'VECTOR index does not support alter'}
        for k, v in pairs({algorithm = 'hnsw', opts = {ef_search = 32}}) do
            t.assert_error_covers({type = 'IllegalParams',
                                   message = "unexpected option '" .. k .. "'"},
                                  idx.alter, idx, {[k] = v})
        end
        t.assert_error_covers(err, idx.alter, idx, {distance = 'l2'})
        t.assert_error_covers(err, idx.alter, idx,
                              {type = 'tree', parts = {{1, 'unsigned'}}})
        t.assert_error_covers(err, idx.rename, idx, 'other')
        local row = box.space._index:get{s.id, idx.id}
        local changed = row:update({{'=', 3, 'other'}})
        t.assert_error_covers(err, box.space._index.replace,
                              box.space._index, changed)
        t.assert_equals(box.space._index:get{s.id, idx.id}, row)
    end)
end

g.test_create_retries_after_allocation_failure = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local opts = {type = 'vector'}
        local errinj = box.error.injection
        errinj.set('ERRINJ_VECTOR_ALLOC', 0)
        local ok, err = pcall(s.create_index, s, 'vec', opts)
        errinj.set('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_not(ok)
        t.assert_equals(err.type, 'OutOfMemory')
        t.assert_equals(s.index.vec, nil)
        t.assert_equals(box.space._index.index.name:get{s.id, 'vec'}, nil)
        local index = s:create_index('vec', opts)
        s:insert{1, require('experimental.embedding').new({1, 0})}
        t.assert_equals(index:len(), 1)
    end)
end
