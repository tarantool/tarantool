local connpool = require('experimental.connpool')
local future--[[@lsp:object]] = connpool.call('f', nil,
    {is_async = true})
