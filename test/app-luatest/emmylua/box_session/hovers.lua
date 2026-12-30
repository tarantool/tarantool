---@type box.session
local session = {}
local ok, err = session.push--[[@lsp:push]]('message')
return ok, err
