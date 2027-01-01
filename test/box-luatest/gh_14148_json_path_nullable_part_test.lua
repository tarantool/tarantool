local server = require('luatest.server')
local t = require('luatest')

local g = t.group('gh-14148', t.helpers.matrix({engine = {'memtx', 'vinyl'}}))

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if box.space.test ~= nil then
            box.space.test:drop()
        end
    end)
end)

g.test_nullable_part_after_non_nullable = function(cg)
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        s:create_index('strict', {parts = {{2, 'string', path = 'name'}},
                                  unique = false})
        s:create_index('loose', {parts = {{2, 'string', path = 'name',
                                           is_nullable = true}},
                                 unique = false})
        t.assert_error_msg_content_equals(
            'Tuple field [2]["name"] required by space format is missing',
            s.insert, s, {1})
        t.assert_error_msg_content_equals(
            'Tuple field [2]["name"] required by space format is missing',
            s.insert, s, {1, {other = 1}})
        s:insert({1, {name = 'a'}})
        t.assert_equals(s.index.strict:select(), {{1, {name = 'a'}}})
        t.assert_equals(s.index.loose:select(), {{1, {name = 'a'}}})
    end, {cg.params.engine})
end

g.test_nullable_part_alone = function(cg)
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:create_index('pk')
        s:create_index('loose', {parts = {{2, 'string', path = 'name',
                                           is_nullable = true}},
                                 unique = false})
        s:insert({1, {other = 1}})
        t.assert_equals(s.index.loose:select(), {{1, {other = 1}}})
    end, {cg.params.engine})
end

g.test_nullable_format_field = function(cg)
    cg.server:exec(function(engine)
        local s = box.schema.space.create('test', {engine = engine})
        s:format({{'id', 'unsigned'}, {'m', 'map', is_nullable = true}})
        s:create_index('pk')
        s:create_index('strict', {parts = {{2, 'string', path = 'name',
                                            is_nullable = false}},
                                  unique = false})
        s:create_index('loose', {parts = {{2, 'string', path = 'name'}},
                                 unique = false})
        t.assert_error_msg_content_equals(
            'Tuple field [2]["name"] required by space format is missing',
            s.insert, s, {1})
    end, {cg.params.engine})
end
