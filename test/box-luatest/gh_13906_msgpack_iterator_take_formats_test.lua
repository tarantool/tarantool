local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
    cg.server:exec(function()
        for i = 1, 5 do
            local s = box.schema.space.create('s' .. i,
                                              {format = {'f' .. i}})
            s:create_index('pk')
            s:insert{i}
        end
        rawset(_G, 'one', function()
            return {1, {t = box.space.s1:get{1}}}
        end)
        -- More formats than the tuple format map cache holds.
        rawset(_G, 'many', function()
            local res = {}
            for i = 1, 5 do
                table.insert(res, box.space['s' .. i]:get{i})
            end
            return res
        end)
    end)
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.before_each(function(cg)
    cg.server:exec(function()
        require('compat').box_tuple_extension = 'new'
    end)
end)

g.after_each(function(cg)
    cg.server:exec(function()
        require('compat').box_tuple_extension = 'default'
    end)
end)

-- Checks that msgpack objects taken from a raw net.box reply keep the tuple
-- formats needed to decode the tuples in it.
g.test_take = function(cg)
    cg.server:exec(function(uri)
        local c = require('net.box').connect(uri)
        local raw = c:call('one', {}, {return_raw = true})

        local taken = raw:iterator():take()
        local row = taken[1][2].t
        t.assert(box.tuple.is(row))
        t.assert_equals(row.f1, 1)

        local extracted = raw:iterator():take_array(1)
        row = extracted[1][1][2].t
        t.assert(box.tuple.is(row))
        t.assert_equals(row.f1, 1)

        raw = c:call('many', {}, {return_raw = true})
        local it = raw:iterator()
        it:decode_array_header()
        extracted = it:take_array(1)
        for i = 1, 5 do
            row = extracted[1][i]
            t.assert(box.tuple.is(row))
            t.assert_equals(row['f' .. i], i)
        end
        c:close()
    end, {cg.server.net_box_uri})
end
