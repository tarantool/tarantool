-- The global box table is available without require().
---@type 'ok' | nil
local snap = box.snapshot()
local _snap = snap

-- Generic `box.once()` forwards argument types to the callback.
box.once('key', function(a, b)
    local _a = a
    local _b = b
end, 1, 'x')

-- Public box members.
local _lib = box.lib.load('cfunc')
