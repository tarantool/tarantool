local server = require('luatest.server')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    cg.server = server:new({
        alias = 'master',
        box_cfg = {memtx_max_tuple_size = 4 * 1024 * 1024},
    })
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.test_recovery_error = function(cg)
    cg.server:exec(function()
        box.schema.func.create('f', {
            body = [[function(tuple)
                return {{'a'}, {string.rep('x', tuple[1])}}
            end]],
            is_deterministic = true,
            opts = {is_multikey = true},
        })
        local s = box.schema.space.create('s')
        s:create_index('pk')
        local fk = s:create_index('fk', {func = 'f', parts = {{1, 'string'}}})
        s:insert{2 * 1024 * 1024}
        t.assert_equals(fk:len(), 2)
        box.snapshot()
    end)

    -- Only the second key exceeds the new limit. Recovery must fail
    -- instead of treating the error as the end of the key list.
    cg.server:restart({
        box_cfg = {memtx_max_tuple_size = 1024 * 1024},
    }, {wait_until_ready = false})
    t.helpers.retrying({}, function()
        local err = "F> can't initialize storage: .*tuple is too large"
        t.assert(cg.server:grep_log(err))
    end)
end
