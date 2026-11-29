local digest = require('digest')
local f = digest.crc32
f(--[[@lsp:call]]'x')
