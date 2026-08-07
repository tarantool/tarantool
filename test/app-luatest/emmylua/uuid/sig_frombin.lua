local uuid = require('uuid')
local f = uuid.frombin
f(--[[@lsp:call]]'0123456789abcdef', 'l')
