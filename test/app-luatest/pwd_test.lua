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
