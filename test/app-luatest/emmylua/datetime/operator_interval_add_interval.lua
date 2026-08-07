local dt = require('datetime')
local i1 = dt.interval.new{day = 1}
local i2 = dt.interval.new{month = 1}

local r--[[@lsp:object]] = i1 + i2
r.--[[@lsp:object_fields]]
