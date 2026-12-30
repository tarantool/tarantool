local server = require('luatest.server')
local t = require('luatest')

local g = t.group('gh-14055', {{engine = 'memtx'}, {engine = 'vinyl'}})

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
    end, {cg.params.engine})
end)

g.after_each(function(cg)
    cg.server:exec(function()
        box.space.test:drop()
    end)
end)

g.test_required = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        s:create_index('sk', {
            unique = false,
            parts = {{2, 'string', path = 'data[*].name'}},
        })
        local bob = {name = 'Bob'}
        local err = 'Tuple field [2]["data"][*]["name"] required by space ' ..
                    'format is missing'
        for _, data in ipairs({
            {box.NULL},
            {box.NULL, bob},
            {bob, box.NULL},
            {bob, box.NULL, bob},
        }) do
            local tuple = {1, {data = data}}
            t.assert_error_msg_equals(err, s.insert, s, tuple)
            t.assert_error_msg_equals(err, s.replace, s, tuple)
            t.assert_error_msg_equals(err, s.upsert, s, tuple, {})
        end
        t.assert_equals(s:select(), {})

        s:insert({1, {data = {bob}}})
        t.assert_error_msg_equals(err, s.update, s, 1,
                                  {{'=', 2, {data = {bob, box.NULL}}}})
        s:insert({2, {data = {}}})
        t.assert_equals(s.index.sk:count(), 1)
    end)
end

g.test_nested = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        s:create_index('sk', {
            unique = false,
            parts = {{2, 'string', path = 'data[*].user.name'}},
        })
        local bob = {user = {name = 'Bob'}}
        t.assert_error_msg_equals(
            'Tuple field [2]["data"][*]["user"]["name"] required by space ' ..
            'format is missing', s.insert, s, {1, {data = {bob, box.NULL}}})
        s:insert({1, {data = {bob}}})
    end)
end

g.test_nullable = function(cg)
    cg.server:exec(function()
        local s = box.space.test
        for _, name in ipairs({'nullable', 'exclude_null'}) do
            s:create_index(name, {
                unique = false,
                parts = {{2, 'string', path = 'data[*].name',
                          is_nullable = true,
                          exclude_null = name == 'exclude_null'}},
            })
        end
        s:insert({1, {data = {{name = 'Bob'}, box.NULL, {name = 'Eve'}}}})
        t.assert_equals(s.index.nullable:count(), 3)
        t.assert_equals(s.index.exclude_null:count(), 2)
    end)
end
