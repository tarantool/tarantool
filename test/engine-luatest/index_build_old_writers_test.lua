local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_old_writers', {
    {engine = 'memtx', pk_type = 'tree'},
    {engine = 'memtx', pk_type = 'hash'},
    {engine = 'vinyl', pk_type = 'tree'},
})

g.before_each(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

local function check_old_writer(cg, fail_build)
    cg.server:exec(function(params, fail_build)
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = params.engine})
        s:create_index('pk', {type = params.pk_type})
        s:insert{1, 10}
        s:insert{2, fail_build and 10 or 20}
        local ready = fiber.channel(1)
        local proceed = fiber.channel(1)
        local writer = fiber.new(function()
            box.begin()
            s:insert{3, 30}
            ready:put(true)
            assert(proceed:get(10))
            box.commit()
        end)
        writer:set_joinable(true)
        t.assert(ready:get(10))

        if fail_build then
            -- The duplicate belongs to committed rows, independently of
            -- the suspended writer's insert.
            t.assert_error_covers({code = box.error.TUPLE_FOUND},
                s.create_index, s, 'sk', {parts = {{2, 'unsigned'}}})
        else
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end
        proceed:put(true)
        local ok, err = writer:join(10)
        if fail_build and params.pk_type == 'hash' then
            -- A failed non-yielding build never invalidates the space.
            t.assert(ok, tostring(err))
            t.assert_equals(s:get{3}, {3, 30})
        else
            t.assert_not(ok)
            t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
            t.assert_equals(s:get{3}, nil)
        end
        t.assert_equals(s:get{1}, {1, 10})
        t.assert_equals(s:get{2}, {2, fail_build and 10 or 20})
        if fail_build then
            t.assert_equals(s.index.sk, nil)
        else
            t.assert_equals(s.index.sk:select{}, {{1, 10}, {2, 20}})
        end
        t.assert_equals(box.space._index_local:select{}, {})
    end, {cg.params, fail_build})
end

g.test_existing_writer = function(cg)
    check_old_writer(cg, false)
end

g.test_existing_writer_failed_build = function(cg)
    check_old_writer(cg, true)
end

local empty = t.group('index_build_empty_vinyl')

empty.before_each(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
    end)
end)

empty.after_each(function(cg)
    cg.server:drop()
end)

empty.test_unprepared_insert = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        local ready = fiber.channel(1)
        local proceed = fiber.channel(1)
        local writer = fiber.new(function()
            box.begin()
            s:insert{1, 10}
            ready:put(true)
            assert(proceed:get(10))
            box.commit()
        end)
        writer:set_joinable(true)
        t.assert(ready:get(10))
        -- The insert is still in the transaction's write set, so the
        -- empty-LSM shortcut must rely on publication to abort its writer.
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        proceed:put(true)
        local ok, err = writer:join(10)
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.TRANSACTION_CONFLICT)
        t.assert_equals(s:select{}, {})
        t.assert_equals(s.index.sk:select{}, {})
        s:insert{1, 20}
        t.assert_equals(s.index.sk:get{20}, {1, 20})
    end)
end

empty.test_prepared_insert = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.space.test
        box.error.injection.set('ERRINJ_WAL_DELAY', true)
        local writer = fiber.new(function() s:insert{1, 10} end)
        writer:set_joinable(true)
        t.helpers.retrying({}, function()
            local tuple = box.atomic({txn_isolation = 'read-committed'},
                                     function() return s:get{1} end)
            t.assert_equals(tuple, {1, 10})
        end)
        local builder = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        builder:set_joinable(true)
        -- A prepared insertion makes the LSM nonempty: the builder must
        -- copy it in a batch rather than take the empty-space shortcut.
        t.helpers.retrying({}, function()
            local marker = box.atomic({txn_isolation = 'read-committed'},
                function() return box.space._index_local:get{s.id, 1} end)
            t.assert(marker)
            t.assert_equals(marker[3], {1})
        end)
        box.error.injection.set('ERRINJ_WAL_DELAY', false)
        local writer_ok, writer_err = writer:join(10)
        local builder_ok, builder_err = builder:join(10)
        t.assert(writer_ok, tostring(writer_err))
        t.assert(builder_ok, tostring(builder_err))
        t.assert_equals(s.index.sk:select{}, {{1, 10}})
        t.assert_equals(box.space._index_local:select{}, {})
    end)
end

empty.test_multistatement_ddl = function(cg)
    cg.server:exec(function()
        for _, commit in ipairs({false, true}) do
            box.begin()
            local s = box.schema.space.create('created', {engine = 'vinyl'})
            s:create_index('pk')
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
            if commit then
                box.commit()
                s:insert{1, 10}
                t.assert_equals(s.index.sk:get{10}, {1, 10})
                s:drop()
            else
                box.rollback()
                t.assert_equals(box.space.created, nil)
            end
        end
    end)
end
