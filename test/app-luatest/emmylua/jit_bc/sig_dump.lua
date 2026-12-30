---@type jit.bc
---@diagnostic disable-next-line: missing-fields
local jit_bc = {}
local f = function() end
jit_bc.dump(--[[@lsp:call]]f)
