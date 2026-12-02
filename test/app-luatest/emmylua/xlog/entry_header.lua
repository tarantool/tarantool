local xlog = require('xlog')

---@type xlog.entry
local entry = xlog.pairs('00000000000000000000.xlog'):head()

local header--[[@lsp:object]] = entry.HEADER
header.--[[@lsp:object_fields]]
