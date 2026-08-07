local dt = require('datetime')
local d1 = dt.new{year = 2020}
local d2 = dt.new{year = 2019}

local r--[[@lsp:object]] = d1 - d2
r.--[[@lsp:object_fields]]
