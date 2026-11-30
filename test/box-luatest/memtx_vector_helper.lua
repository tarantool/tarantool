local t = require('luatest')

local function wait_for_compaction(idx, previous_rebuilds)
    t.helpers.retrying({timeout = 30}, function()
        t.assert_gt(idx:stat().maintenance.rebuilds, previous_rebuilds)
    end)
end

local function compact_and_wait(idx)
    local rebuilds = idx:stat().maintenance.rebuilds
    idx:compact()
    wait_for_compaction(idx, rebuilds)
end

-- The caller holds the worker at ERRINJ_VECTOR_REBUILD_DELAY.
local function start_delayed_compaction(idx)
    local rebuilds = idx:stat().maintenance.rebuilds
    idx:compact()
    t.helpers.retrying({}, function()
        t.assert(idx:stat().maintenance.running)
    end)
    return rebuilds
end

return {
    compact_and_wait = compact_and_wait,
    start_delayed_compaction = start_delayed_compaction,
    wait_for_compaction = wait_for_compaction,
}
