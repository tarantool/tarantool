local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl', t.helpers.matrix{
    on_disk = {false, true},
    nullable = {false, true},
    isolation = {'read-committed', 'read-confirmed'},
    rollback = {false, true},
})

g.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {vinyl_cache = 0}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        for _, name in ipairs({'ERRINJ_BUILD_INDEX_DELAY', 'ERRINJ_WAL_DELAY',
                              'ERRINJ_WAL_WRITE'}) do
            box.error.injection.set(name, false)
        end
        if box.space.test ~= nil then box.space.test:drop() end
    end)
end)

g.test_prepared_owner = function(cg)
    cg.server:exec(function(params)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10} end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local build = fiber.new(function()
            s:create_index('sk', {parts = {
                {2, 'unsigned', is_nullable = params.nullable},
            }})
        end)
        build:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert(cursor)
            t.assert_ge(cursor[3][1], 2)
        end)
        if params.on_disk then box.snapshot() end

        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local owner = fiber.new(function() s:replace{1, 700} end)
        owner:set_joinable(true)
        -- The owner must have prepared its PK and hidden SK writes before
        -- the conflicting writer starts. Fiber scheduling alone is not enough.
        t.helpers.retrying({}, function()
            local tuple = box.atomic({txn_isolation = 'read-committed'},
                                     function() return s:get{1} end)
            t.assert_equals(tuple, {1, 700})
        end)
        local confirmed = box.atomic({txn_isolation = 'read-confirmed'},
                                     function() return s:get{1} end)
        t.assert_equals(confirmed, {1, 10})
        local checked = fiber.channel(1)
        local writer = fiber.new(function()
            box.begin{txn_isolation = params.isolation}
            local ok, err = pcall(s.replace, s, {2, 700})
            checked:put(true)
            if not ok then
                box.rollback()
                return false, err
            end
            return pcall(box.commit)
        end)
        writer:set_joinable(true)
        t.assert(checked:get(10))

        box.error.injection.set('ERRINJ_WAL_WRITE', params.rollback)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local owner_ok, owner_err = owner:join(10)
        box.error.injection.set('ERRINJ_WAL_WRITE', false)
        local joined, writer_ok, writer_err = writer:join(10)
        t.assert(joined)
        if params.rollback then
            t.assert_not(owner_ok)
            t.assert_equals(owner_err.code, box.error.WAL_IO)
            -- Rolling the prepared source back must also remove its hidden
            -- entry, so the rejected writer can claim this key on retry.
            s:replace{2, 700}
        else
            t.assert(owner_ok, tostring(owner_err))
        end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        local built, build_err = build:join(10)
        t.assert(built, tostring(build_err))
        local expected_owner = params.rollback and 2 or 1
        t.assert_equals(s.index.sk:select{700}, {{expected_owner, 700}})
        t.assert_not(writer_ok)
        t.assert_equals(writer_err.code, box.error.TUPLE_FOUND)
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end, {cg.params})
end

-- If the declared SK contains all PK parts, its uniqueness lookup uses a
-- point lookup instead of an iterator. Replacing the same prepared owner must
-- still succeed when this path checks both the hidden SK and its PK tuple.
local full = t.group('index_build_vinyl_full_key',
                     t.helpers.matrix{on_disk = {false, true}})

full.before_all(function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server = server:new({box_cfg = {vinyl_cache = 0}})
    cg.server:start()
end)

full.after_all(function(cg)
    cg.server:drop()
end)

full.test_prepared_owner = function(cg)
    cg.server:exec(function(on_disk)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        for i = 1, 30 do s:insert{i, i * 10, 0} end
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', true)
        local build = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}, {1, 'unsigned'}}})
        end)
        build:set_joinable(true)
        t.helpers.retrying({}, function()
            local cursor = box.space._index_local:get{s.id, 1}
            t.assert(cursor)
            t.assert_ge(cursor[3][1], 1)
        end)
        if on_disk then box.snapshot() end

        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local owner = fiber.new(function() s:replace{1, 700, 1} end)
        owner:set_joinable(true)
        t.helpers.retrying({}, function()
            local tuple = box.atomic({txn_isolation = 'read-committed'},
                                     function() return s:get{1} end)
            t.assert_equals(tuple, {1, 700, 1})
        end)
        local writer = fiber.new(function() s:replace{1, 700, 2} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            local tuple = box.atomic({txn_isolation = 'read-committed'},
                                     function() return s:get{1} end)
            t.assert_equals(tuple, {1, 700, 2})
        end)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        t.assert(owner:join(10))
        t.assert(writer:join(10))
        box.error.injection.set('ERRINJ_BUILD_INDEX_DELAY', false)
        t.assert(build:join(10))
        t.assert_equals(s.index.sk:get{700, 1}, {1, 700, 2})
        t.assert_equals(s.index.sk:select{10}, {})
        local rows = s.index.sk:select{}
        table.sort(rows, function(a, b) return a[1] < b[1] end)
        t.assert_equals(rows, s:select{})
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end, {cg.params.on_disk})
end
