local dt = require('datetime')
local d1 = dt.new{year = 2020}
local i1 = dt.interval.new{day = 1}

local r--[[@lsp:object]] = d1 - i1
r.--[[@lsp:object_fields]]
