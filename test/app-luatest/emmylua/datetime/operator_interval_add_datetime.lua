local dt = require('datetime')
local i1 = dt.interval.new{day = 1}
local d1 = dt.new{year = 2020}

local r--[[@lsp:object]] = i1 + d1
r.--[[@lsp:object_fields]]
