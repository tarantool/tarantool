#!/usr/bin/env tarantool

local pwd = require("pwd")

local test = require("tap").test("pwd")
test:plan(7)

local base_group = pwd.getgr()
local base_user  = pwd.getpw()

test:is_deeply(pwd.getpw(base_user.id),   base_user, "checking user by id")
test:is_deeply(pwd.getpw(base_user.name), base_user, "checking user by name")

test:is_deeply(pwd.getgr(base_group.id),   base_group, "checking group by id")
test:is_deeply(pwd.getgr(base_group.name), base_group, "checking group by name")

test:ok(#pwd.getpwall() > 0, "check output of getpwall")
test:ok(#pwd.getgrall() > 0, "check output of getgrall")

test:test("nobody IDs", function(test)
    local pipe = assert(io.popen("id -u nobody 2>/dev/null && " ..
                                 "id -g nobody && id -gn nobody 2>/dev/null"))
    local uid = pipe:read("*l")
    local gid = pipe:read("*l")
    local group_name = pipe:read("*l")
    pipe:close()
    if uid == nil then
        test:plan(1)
        test:skip("no nobody account")
        return
    end
    -- id -gn can print the numeric GID when the group has no name.
    local has_group = group_name ~= nil and group_name ~= gid
    uid = assert(tonumber(uid))
    gid = assert(tonumber(gid))

    test:plan(has_group and 5 or 3)
    local user = pwd.getpw("nobody") or {}
    test:is(user.id, uid, "checking nobody's user id")
    test:is_deeply(pwd.getpw(uid), user, "looking up nobody by user id")

    if not has_group then
        test:skip("nobody's primary group is not in the group database")
        return
    end
    local group = pwd.getgr(group_name) or {}
    test:is((user.group or {}).id, gid, "checking nobody's primary group id")
    test:is(group.id, gid, "checking the primary group id by name")
    test:is_deeply(pwd.getgr(gid), group, "looking up the primary group by id")
end)

os.exit(test:check() == true and 0 or 1)
