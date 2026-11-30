local server = require('luatest.server')
local t = require('luatest')

local g = t.group('memtx_vector_ddl', {{mvcc = false}, {mvcc = true}})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = cg.params.mvcc}})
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
        local options = {type = 'experimental.vector', dimension = 2,
                         distance = 'euclid', algorithm = 'hnsw',
                         connectivity = 8, ef_construction = 32, ef_search = 16,
                         unique = false, parts = {{2, 'embedding'}}}
        s:create_index('vec', options)
        local stored = box.space._index:get{s.id, 1}[5]
        t.assert_equals(stored.distance, 'euclid')
        t.assert_equals(stored.algorithm, 'hnsw')
        t.assert_equals(stored.connectivity, options.connectivity)
        t.assert_equals(stored.ef_construction, options.ef_construction)
        t.assert_equals(stored.ef_search, options.ef_search)
        options.distance = 'cosine'
        local cosine = s:create_index('cosine', options)
        s:insert{1, embedding.new({10, 0})}
        s:insert{2, embedding.new({1, 1})}
        local vector = embedding.new({1, 0})
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 2)
        t.assert_equals(cosine:stat().config.distance, 'cosine')
        t.assert_equals(cosine:vector_search(vector, {limit = 1})[1][1], 1)
    end)
end

g.test_invalid_algorithm_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local function invalid(options, name, details)
            options.type = 'experimental.vector'
            t.assert_error_covers({name = name, details = details},
                                  s.create_index, s, 'vec', options)
        end
        for _, distance in ipairs({'unknown', 'manhattan', 'l2', 'ip'}) do
            invalid({distance = distance}, 'WRONG_INDEX_OPTIONS',
                    "distance must be one of 'euclid', 'cosine', or " ..
                    "'inner_product'")
        end
        invalid({algorithm = 'other'}, 'WRONG_INDEX_OPTIONS',
                'unknown VECTOR algorithm')
        for _, opts in ipairs({
            {connectivity = 3}, {connectivity = 65},
            {connectivity = 16, ef_construction = 15},
            {ef_construction = 8193}, {ef_search = 0}, {ef_search = 8193},
        }) do
            invalid(opts, 'MODIFY_INDEX',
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
            type = 'rtree', distance = 'cosine', parts = {{3, 'array'}},
        })
    end)
end

g.test_non_string_distance = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local catalog = box.space._index
        local opts = {unique = false, distance = 4}
        local function check(kind, parts)
            t.assert_error_covers({
                name = 'WRONG_INDEX_OPTIONS',
                details = "'distance' must be enum",
            }, catalog.insert, catalog, {s.id, 1, 'idx', kind, opts, parts})
        end
        check('rtree', {{2, 'array'}})
        check('vector', {{1, 'embedding'}})
    end)
end

g.test_vector_options_require_vector_index = function(cg)
    cg.server:exec(function()
        for _, engine in ipairs({'memtx', 'vinyl'}) do
            local s = box.schema.space.create('vector_options',
                                             {engine = engine})
            t.assert_error_covers({
                name = 'WRONG_INDEX_OPTIONS',
                details = "distance must be either 'euclid' or 'manhattan'",
            }, s.create_index, s, 'pk', {type = 'tree', distance = 'cosine'})
            for _, opts in ipairs({
                {algorithm = 'hnsw'},
                {connectivity = 16},
                {ef_construction = 200},
                {ef_search = 64},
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

g.test_if_not_exists = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local opts = {if_not_exists = true, ef_search = 16}
        local existing, status = s:create_index('pk', opts)
        t.assert_is(existing, s.index.pk)
        t.assert_equals(status, 'not created')
        opts.type = 'experimental.vector'
        local idx = s:create_index('vec', opts)
        existing, status = s:create_index('vec', opts)
        t.assert_is(existing, idx)
        t.assert_equals(status, 'not created')
    end)
end

g.test_alter_index_type = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('secondary', {unique = false})
        local opts = {}
        idx:alter(opts)
        t.assert_equals(opts.type, 'tree')
        t.assert_error_covers({
            type = 'IllegalParams',
            message = "Use 'experimental.vector' to create a VECTOR index",
        }, idx.alter, idx, {type = 'VeCtOr', parts = {{2, 'embedding'}}})
        idx:alter{type = 'Experimental.Vector', parts = {{2, 'embedding'}}}
        t.assert_equals(box.space._index:get{s.id, idx.id}.type, 'vector')
        local row = s:insert{1, require('experimental.embedding').new({1, 0})}
        t.assert_equals(idx:vector_search(row[2], {limit = 1}), {row})
        idx:alter{type = 'tree', parts = {{1, 'unsigned'}}}
        t.assert_equals(idx:select{1}, {row})
    end)
end

g.test_catalog_recovery = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_ddl
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               distance = 'inner_product', algorithm = 'hnsw',
                               connectivity = 12, ef_construction = 48,
                               unique = false, parts = {{2, 'embedding'}}})
        s:insert{1, embedding.new({1, 0})}
        s:insert{2, embedding.new({10, 0})}
        box.snapshot()
        s.index.vec:alter{ef_search = 24}
    end)
    cg.server:restart()
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local opts = box.space._index:get{s.id, 1}[5]
        t.assert_equals(opts.distance, 'inner_product')
        t.assert_equals(s.index.vec:stat().config.distance, opts.distance)
        t.assert_equals(opts.connectivity, 12)
        t.assert_equals(opts.ef_construction, 48)
        t.assert_equals(opts.ef_search, 24)
        local vector = require('experimental.embedding').new({1, 0})
        local rows, _, distances = s.index.vec:vector_search(vector, {
            limit = 1, with_distance = true,
        })
        t.assert_equals({rows[1][1], distances[1]}, {2, -9})
    end)
end

g.test_path_and_nullable = function(cg)
    cg.server:exec(function()
        local embedding = require('experimental.embedding')
        local s = box.space.vector_ddl
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'map'}})
        local parts = {{field = 2, type = 'embedding', path = 'embedding'}}
        s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                               unique = false, parts = parts})
        local vector = embedding.new({1, 0})
        s:insert{1, {embedding = vector}}
        t.assert_equals(s.index.vec:vector_search(vector, {limit = 1})[1][1], 1)
        s.index.vec:drop()
        parts[1].is_nullable = true
        t.assert_equals(pcall(function()
            s:create_index('vec', {type = 'experimental.vector', dimension = 2,
                                   unique = false, parts = parts})
        end), false)
    end)
end

g.test_exclude_null_on_update = function(cg)
    cg.server:exec(function()
        local value = require('experimental.embedding').new({1, 0})
        local s = box.space.vector_ddl
        s:format({{name = 'id', type = 'unsigned'},
                  {name = 'vec', type = 'embedding', default = value}})
        -- The Lua schema API makes parts with exclude_null nullable.
        local parts = {{field = 1, type = 'embedding', exclude_null = true}}
        box.space._index:insert{s.id, 1, 'vec', 'vector',
                                {unique = false, dimension = 2}, parts}
        s:insert{1, value}
        s:update(1, {{'=', 2, box.NULL}})
        t.assert_equals(s.index.vec:vector_search(value, {limit = 1}), {})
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
                {details = 'Vector index can not be unique'})
        invalid({unique = false}, 'MODIFY_INDEX',
                {details = 'primary key must be unique'})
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

g.test_vector_defaults = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {type = 'Experimental.VeCtOr'})
        local def = box.space._index:get{s.id, idx.id}
        t.assert_equals(def[4], 'vector')
        t.assert_equals(idx.type, 'VECTOR')
        t.assert_equals(idx.dimension, 2)
        t.assert_equals(idx.parts[1].fieldno, 2)
        t.assert_equals(idx.parts[1].type, 'embedding')
    end)
end

g.test_alter_hnsw_options = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {
            type = 'experimental.vector',
            connectivity = 8, ef_construction = 32,
        })
        local generation = idx:stat().hnsw.generation
        s:insert{1, require('experimental.embedding').new({1, 0})}
        idx:rename('other')
        t.assert_is(idx, s.index.other)
        local alter_opts = {ef_search = 24}
        idx:alter(alter_opts)
        t.assert_equals(alter_opts.type, nil)
        idx:alter(alter_opts)
        t.assert_equals(idx:stat().config.ef_search, 24)
        t.assert_equals(idx:stat().hnsw.generation, generation)
        local catalog = box.space._index
        local key = {s.id, idx.id}
        local opts = catalog:get(key).opts
        t.assert_equals(opts.connectivity, 8)
        t.assert_equals(opts.ef_construction, 32)
        t.assert_equals(opts.ef_search, 24)
        t.assert_error_covers({name = 'WRONG_INDEX_OPTIONS'}, idx.alter, idx,
                              {algorithm = 'other'})
        t.assert_error_covers({name = 'MODIFY_INDEX'}, idx.alter, idx,
                              {connectivity = 33})
        s:delete{1}
        idx:alter{connectivity = 12}
        local stat = idx:stat().hnsw
        t.assert_equals(stat.connectivity, 12)
        t.assert_not_equals(stat.generation, generation)
        catalog:update(key, {{'=', '[5].ef_construction', 48}})
        t.assert_equals(idx:stat().hnsw.ef_construction, 48)
        t.assert_not_equals(idx:stat().hnsw.generation, stat.generation)
    end)
end

g.test_alter_rebuild = function(cg)
    cg.server:exec(function()
        local e = require('experimental.embedding').new
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {type = 'experimental.vector',
                                           distance = 'euclid'})
        local a = s:insert{1, e({10, 0}), e({1, 0, 0})}
        local b = s:insert{2, e({1, 1}), e({0, 1, 0})}
        local rv = box.read_view.open()
        s:delete{1}
        s:delete{2}
        idx:alter{distance = 'cosine', dimension = 3,
                  parts = {{3, 'embedding'}}}
        t.assert_equals(idx.dimension, 3)
        s:insert(a)
        s:insert(b)
        t.assert_equals(idx:vector_search(b[3], {limit = 1}), {b})
        rv:with(function()
            local old = rv.space.vector_ddl.index.vec
            t.assert_equals(old:vector_search(e({1, 0}), {limit = 1}), {b})
        end)
        rv:close()
    end)
end

g.test_failed_alter_preserves_graph = function(cg)
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local idx = s:create_index('vec', {type = 'experimental.vector',
                                           distance = 'euclid'})
        local row = s:insert{1, require('experimental.embedding').new({0, 0})}
        local def = box.space._index:get{s.id, idx.id}
        local generation = idx:stat().hnsw.generation
        local err = {name = 'UNSUPPORTED_INDEX_FEATURE',
                     feature = 'building on a nonempty space'}
        t.assert_error_covers(err, s.create_index, s, 'other',
                              {type = 'experimental.vector'})
        t.assert_equals(s.index.other, nil)
        for _, opts in ipairs({
            {dimension = 3}, {distance = 'cosine'},
            {connectivity = 8}, {ef_construction = 64},
        }) do
            t.assert_error_covers(err, idx.alter, idx, opts)
            t.assert_equals(box.space._index:get{s.id, idx.id}, def)
            t.assert_equals(idx:stat().hnsw.generation, generation)
            t.assert_equals(idx:vector_search(row[2], {limit = 1}), {row})
        end
    end)
end

g.test_create_retries_after_allocation_failure = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local s = box.space.vector_ddl
        local opts = {type = 'experimental.vector'}
        local errinj = box.error.injection
        errinj.set('ERRINJ_VECTOR_ALLOC', 0)
        local ok, err = pcall(s.create_index, s, 'vec', opts)
        errinj.set('ERRINJ_VECTOR_ALLOC', -1)
        t.assert_not(ok)
        t.assert_equals(err.type, 'OutOfMemory')
        t.assert_equals(s.index.vec, nil)
        t.assert_equals(box.space._index.index.name:get{s.id, 'vec'}, nil)
        local index = s:create_index('vec', opts)
        local before = index:bsize()
        s:insert{1, require('experimental.embedding').new({1, 0})}
        t.assert_gt(index:bsize(), before)
    end)
end
