local server = require('luatest.server')
local t = require('luatest')

local g = t.group('gh-14068', t.helpers.matrix({ffi = {true, false}}))

g.before_all(function(cg)
    cg.server = server:new()
    cg.server:start()
    cg.server:exec(function(ffi)
        local tweaks = require('internal.tweaks')
        tweaks.box_read_view_ffi = ffi
        local s = box.schema.space.create('test')
        s:create_index('pk')
        s:insert{1}
        s:insert{2}
    end, {cg.params.ffi})
end)

g.after_all(function(cg)
    cg.server:drop()
end)

-- Checks that read view select returns only the array of tuples unless
-- fetch_pos is set, like regular index select does.
g.test_select_ret_count = function(cg)
    cg.server:exec(function()
        local rv = box.read_view.open()
        local idx = rv.space.test.index.pk
        t.assert_equals(select('#', idx:select({1})), 1)
        t.assert_equals(select('#', idx:select({1}, {fetch_pos = false})), 1)
        local tuples, pos = idx:select({}, {limit = 1, fetch_pos = true})
        t.assert_equals(tuples, {{1}})
        t.assert_equals(idx:select({}, {after = pos}), {{2}})
        rv:close()
    end)
end
