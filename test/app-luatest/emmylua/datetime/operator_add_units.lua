local dt = require('datetime')
local d1 = dt.new{year = 2020}

local r--[[@lsp:object]] = d1 + {day = 1}
r.--[[@lsp:object_fields]]
