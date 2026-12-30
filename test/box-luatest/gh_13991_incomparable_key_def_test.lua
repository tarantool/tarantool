local key_def = require('key_def')
local merger = require('merger')
local t = require('luatest')

local g = t.group()

g.test_compare_keys = function()
    for _, type in ipairs({'any', 'array', 'map'}) do
        local kd = key_def.new({
            {fieldno = 1, type = 'unsigned'},
            {fieldno = 2, type = type},
        })
        t.assert_error_msg_equals('Unsupported field type: ' .. type,
                                  kd.compare_keys, kd, {1, {1}}, {1, {2}})
    end
    local kd = key_def.new({{fieldno = 1, type = 'unsigned'}})
    t.assert_equals(kd:compare_keys({1}, {2}), -1)
end

g.test_merger_new = function()
    for _, type in ipairs({'any', 'array', 'map'}) do
        local kd = key_def.new({
            {fieldno = 1, type = 'unsigned'},
            {fieldno = 2, type = type},
        })
        t.assert_error_msg_equals('Unsupported field type: ' .. type,
                                  merger.new, kd, {
            merger.new_source_fromtable({{1, {1}}}),
            merger.new_source_fromtable({{1, {2}}}),
        })
    end
    local kd = key_def.new({{fieldno = 1, type = 'unsigned'}})
    local m = merger.new(kd, {
        merger.new_source_fromtable({{1}, {3}}),
        merger.new_source_fromtable({{2}}),
    })
    t.assert_equals(m:select(), {{1}, {2}, {3}})
end
