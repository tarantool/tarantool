local dt = require('datetime')
local i1 = dt.interval.new{day = 1}

local r--[[@lsp:object]] = i1 + {day = 1}
r.--[[@lsp:object_fields]]
