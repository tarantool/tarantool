local digest = require('digest')
local f = digest.xxhash32
f(--[[@lsp:call]]'x')
