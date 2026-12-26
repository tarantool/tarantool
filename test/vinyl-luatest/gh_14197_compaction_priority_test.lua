local server = require('luatest.server')
local t = require('luatest')

local g = t.group('vinyl.compaction_priority', {
    -- Exercise both a larger and a smaller second slice.
    {first_batch_size = 10, run_size_ratio = 1.001},
    {first_batch_size = 20, run_size_ratio = 1.001},
    -- The next level's target can exceed the range of uint64_t.
    {first_batch_size = 10, run_size_ratio = 1e20},
})

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {vinyl_cache = 0}})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

local function snapshot_twice(params)
    local s = box.schema.space.create('test', {engine = 'vinyl'})
    s:create_index('pk', {run_size_ratio = params.run_size_ratio})
    for k = 1, params.first_batch_size do
        s:replace{k}
    end
    box.snapshot()
    for k = params.first_batch_size + 1, 30 do
        s:replace{k}
    end
    box.snapshot()
    return s:count()
end

g.test_snapshot = function(cg)
    local ok, result = pcall(cg.server.exec, cg.server, snapshot_twice,
                             {cg.params}, {timeout = 30})
    if not ok then
        -- A spinning TX thread cannot process SIGTERM during teardown.
        cg.server.process:kill('KILL', {quiet = true})
        error(result, 0)
    end
    t.assert_equals(result, 30)
end
