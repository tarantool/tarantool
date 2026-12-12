local popen = require('popen')
local t = require('luatest')

local g = t.group()

g.test_setsid = function()
    local script = [[
        local ffi = require('ffi')
        ffi.cdef('int getpid(void); int getsid(int pid);')
        assert(ffi.C.getsid(0) == ffi.C.getpid(), 'child is not session leader')
    ]]
    local argv = {arg[-1], '-e', script}
    local ph = assert(popen.new(argv, {setsid = true}))
    local status = ph:wait()
    ph:close()
    t.assert_covers(status, {exit_code = 0})
end
