local dt = require('datetime')

-- tzoffset accepts both a number and a string with the offset.
local d1 = dt.new{tzoffset = 180}
local d2 = dt.new{tzoffset = '+0300'}
d2:set{tzoffset = '+0300'}
dt.parse('1970-01-01T00:00:00', {tzoffset = '+0300'})

-- usec and msec accept fractional values.
local d3 = dt.new{usec = 0.5}
local i2 = dt.interval.new{msec = 0.5}

-- TZ returns an index for a name and a name for an index.
---@type integer?
local index = dt.TZ['Europe/Moscow']
---@type string?
local name = dt.TZ[947]

return d1, d2, d3, i2, index, name
