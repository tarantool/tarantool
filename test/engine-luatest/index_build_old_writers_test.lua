local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_old_writers', {
    {engine = 'memtx', pk_type = 'tree'},
    {engine = 'memtx', pk_type = 'hash'},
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
