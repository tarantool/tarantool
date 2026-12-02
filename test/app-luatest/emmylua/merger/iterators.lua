local merger = require('merger')

local source = merger.new_source_fromtable({{1}})
local tuples = source:pairs():totable()
local ipairs_tuples = source:ipairs():totable()

return tuples, ipairs_tuples
