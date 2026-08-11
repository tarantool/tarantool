local connpool = require('experimental.connpool')
connpool.call(--[[@lsp:call]]'f', nil,
    {buffer = require('buffer').ibuf()})
