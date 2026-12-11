local pwd = require('pwd')
local t = require('luatest')

local g = t.group()

g.before_all(function(cg)
    local cmd = 'id -u nobody 2>/dev/null && id -g nobody && ' ..
                'id -gn nobody 2>/dev/null'
    local pipe = assert(io.popen(cmd))
    local uid = pipe:read('*l')
    local gid = pipe:read('*l')
    local group_name = pipe:read('*l')
    pipe:close()
    if uid == nil then
        return
    end
    cg.uid = assert(tonumber(uid))
    cg.gid = assert(tonumber(gid))
    -- id -gn can print the numeric GID when the group has no name.
    if group_name ~= gid then
        cg.group_name = group_name
    end
end)

g.test_nobody_uid = function(cg)
    t.skip_if(jit.os ~= 'OSX' and cg.uid == nil, 'no nobody account')
    t.assert_is_not(cg.uid, nil, 'id -u nobody returned no UID')
    local user = pwd.getpw('nobody')
    t.assert(user)
    t.assert_equals(user.id, cg.uid)
    t.assert_equals(pwd.getpw(cg.uid), user)
end

g.test_nobody_gid = function(cg)
    t.skip_if(jit.os ~= 'OSX' and cg.group_name == nil,
              'no primary group for nobody')
    t.assert_is_not(cg.group_name, nil, 'id -gn nobody returned no group name')
    local group = pwd.getgr(cg.group_name)
    t.assert(group)
    t.assert_equals(group.id, cg.gid)
    t.assert_equals(pwd.getgr(cg.gid), group)
    t.assert_equals(pwd.getpw('nobody').group, group)
end

g.test_invalid_ids = function()
    for _, id in ipairs({-2, 0.9, 2^32, math.huge, -math.huge, 0 / 0}) do
        t.assert_is(pwd.getpw(id), nil, ('UID %s'):format(id))
        t.assert_is(pwd.getgr(id), nil, ('GID %s'):format(id))
    end
end

local id_boundaries = t.group('id_boundaries', {
    {id = 0},
    {id = 2^32 - 1},
})

local function check_id_boundary(entries, id, lookup)
    for _, entry in ipairs(entries) do
        if entry.id == id then
            local found = lookup(id)
            t.assert(found)
            t.assert_equals(found.id, id)
            return
        end
    end
    t.skip('no entry with ID ' .. id)
end

id_boundaries.test_uid = function(cg)
    check_id_boundary(pwd.getpwall(), cg.params.id, pwd.getpw)
end

id_boundaries.test_gid = function(cg)
    check_id_boundary(pwd.getgrall(), cg.params.id, pwd.getgr)
end
