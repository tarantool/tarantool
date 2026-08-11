local connpool = require('experimental.connpool')
local count--[[@lsp:object]] = connpool.call('f', nil,
    {buffer = require('buffer').ibuf()})
