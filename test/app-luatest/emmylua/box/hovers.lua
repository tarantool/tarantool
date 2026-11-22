---@type box.txn_options
local opts = {}
local _level = opts.txn_isolation--[[@lsp:txn_isolation]]
local _snapshot = box.snapshot--[[@lsp:snapshot]]
local _once = box.once--[[@lsp:once]]
local _watch = box.watch--[[@lsp:watch]]
local _on_commit = box.on_commit--[[@lsp:on_commit]]
