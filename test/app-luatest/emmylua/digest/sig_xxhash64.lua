local digest = require('digest')
local f = digest.xxhash64
f(--[[@lsp:call]]'x')
