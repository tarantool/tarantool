local errno = require('errno')
local ffi = require('ffi')
local fio = require('fio')
local socket = require('socket')
local t = require('luatest')

local g = t.group()

g.test_from_fd = function()
    local errmsg = 'fd must be a number'
    t.assert_error_msg_content_equals(errmsg, socket.from_fd)
    t.assert_error_msg_content_equals(errmsg, socket.from_fd, 'foo')

    local s1 = socket('AF_INET', 'SOCK_STREAM', 'tcp')
    t.assert(s1)
    local s2 = socket.from_fd(s1:fd())
    t.assert(s2)
    t.assert_equals(s2:fd(), s1:fd())
    t.assert_equals(s2.itype, socket.internal.SO_TYPE.SOCK_STREAM)

    t.assert(s1:close())
    t.assert_not(s2:close())

    s1 = socket('AF_INET', 'SOCK_DGRAM', 'udp')
    t.assert(s1)
    s2 = socket.from_fd(s1:fd())
    t.assert(s2)
    t.assert_equals(s2:fd(), s1:fd())
    t.assert_equals(s2.itype, socket.internal.SO_TYPE.SOCK_DGRAM)

    t.assert(s1:close())
    t.assert_not(s2:close())

    local invalid_fd = 100500
    local s = socket.from_fd(invalid_fd)
    t.assert(s)
    t.assert(s:fd(), invalid_fd)
    t.assert(s.itype, 0)
    t.assert_not(s:close())
end

g.test_detach = function()
    local s1 = socket('AF_INET', 'SOCK_STREAM', 'tcp')
    t.assert(s1)
    local s2 = socket.from_fd(s1:fd())
    t.assert(s2)
    t.assert_error_msg_content_equals('Usage: socket:method()', s1.detach)
    t.assert_is(s1:detach(), nil)
    local errmsg = 'attempt to use closed socket'
    t.assert_error_msg_content_equals(errmsg, s1.detach, s1)
    t.assert_error_msg_content_equals(errmsg, s1.close, s1)
    t.assert(s2:close())

    s1 = socket('AF_UNIX', 'SOCK_STREAM', 0)
    t.assert(s1)
    s2 = socket.from_fd(s1:fd())
    t.assert(s2)
    t.assert_is(s1:detach())
    s1 = nil -- luacheck: ignore
    collectgarbage('collect')
    t.assert_is_not(s2:name(), nil)
    t.assert(s2:close())
end

g.test_socketpair = function()
    ---@diagnostic disable-next-line: missing-parameter
    t.assert_is(socket.socketpair(), nil)
    t.assert_equals(errno(), errno.EINVAL)
    ---@diagnostic disable-next-line: missing-parameter
    t.assert_is(socket.socketpair('foo'), nil)
    t.assert_equals(errno(), errno.EINVAL)
    ---@diagnostic disable-next-line: missing-parameter
    t.assert_is(socket.socketpair('AF_UNIX', 'bar'), nil)
    t.assert_equals(errno(), errno.EINVAL)
    t.assert_is(socket.socketpair('AF_UNIX', 'SOCK_STREAM', 'baz'), nil)
    t.assert_equals(errno(), errno.EPROTOTYPE)
    t.assert_is(socket.socketpair('AF_INET', 'SOCK_STREAM', 0), nil)
    t.assert_equals(errno(), errno.EOPNOTSUPP)

    local s1, s2 = socket.socketpair('AF_UNIX', 'SOCK_STREAM', 0)
    t.assert(s1)
    t.assert(s2)
    t.assert(s1:nonblock())
    t.assert(s2:nonblock())
    t.assert_equals(s1:send('foo'), 3)
    t.assert_equals(s2:recv(), 'foo')
    t.assert(s1:close())
    t.assert(s2:close())
end

local timeout_group = t.group('socket_timeout', {
    {option = 'SO_RCVTIMEO'},
    {option = 'SO_SNDTIMEO'},
})

timeout_group.before_each(function(cg)
    cg.sock = socket('AF_INET', 'SOCK_STREAM', 'tcp')
    t.assert(cg.sock)
end)

timeout_group.after_each(function(cg)
    local s, file = cg.sock, cg.file
    cg.sock, cg.file = nil, nil
    if file then
        if s then
            s:detach()
        end
        t.assert(file:close())
    elseif s then
        t.assert(s:close())
    end
end)

timeout_group.test_round_trip = function(cg)
    local s, option = cg.sock, cg.params.option
    t.assert(s:setsockopt('SOL_SOCKET', option, 1.5))
    local timeout = s:getsockopt('SOL_SOCKET', option)
    t.assert_type(timeout, 'number')
    -- Darwin stores the timeval directly; Linux can round to a kernel tick.
    local margin = jit.os == 'OSX' and 0 or 0.01
    t.assert_almost_equals(timeout, 1.5, margin)

    t.assert(s:setsockopt('SOL_SOCKET', option, 0))
    t.assert_equals(s:getsockopt('SOL_SOCKET', option), 0)
end

timeout_group.test_submicrosecond = function(cg)
    local s, option = cg.sock, cg.params.option
    -- A positive value below timeval precision must not disable the timeout.
    t.assert(s:setsockopt('SOL_SOCKET', option, 2.5e-7))
    local timeout = s:getsockopt('SOL_SOCKET', option)
    t.assert_gt(timeout, 0)

    -- One microsecond gives the minimum after any kernel rounding.
    t.assert(s:setsockopt('SOL_SOCKET', option, 1e-6))
    local minimum = s:getsockopt('SOL_SOCKET', option)
    if jit.os == 'OSX' then
        t.assert_equals(minimum, 1e-6)
    end
    t.assert_equals(timeout, minimum)
end

timeout_group.test_fractional_carry = function(cg)
    local s, option = cg.sock, cg.params.option
    -- Rounding to 1000000 microseconds must carry into the seconds field.
    t.assert(s:setsockopt('SOL_SOCKET', option, 1 - 2.5e-7))
    t.assert_equals(s:getsockopt('SOL_SOCKET', option), 1)
end

timeout_group.test_large_timeout = function(cg)
    t.skip_if(jit.os ~= 'OSX' and jit.os ~= 'Linux',
              '64-bit socket timeouts are checked on Darwin and Linux')
    t.skip_if(ffi.sizeof('long') < 8, 'requires 64-bit timeval seconds')
    local s, option = cg.sock, cg.params.option
    t.assert(s:setsockopt('SOL_SOCKET', option, 2^31))
    t.assert_equals(s:getsockopt('SOL_SOCKET', option), 2^31)
end

timeout_group.test_invalid_values = function(cg)
    local s, option = cg.sock, cg.params.option
    local errmsg = ('Socket option %s expects a number'):format(option)
    for _, value in ipairs({'1.5', true, false, 1LL}) do
        t.assert_error_msg_content_equals(errmsg, s.setsockopt, s, 'SOL_SOCKET',
                                          option, value)
    end
    for _, value in ipairs({-1, math.huge, 0 / 0, 2^63}) do
        t.assert_equals(s:setsockopt('SOL_SOCKET', option, value), false)
        t.assert_equals(s:errno(), errno.EINVAL)
    end
    t.assert(s:setsockopt('SOL_SOCKET', option, 0))
    t.assert_equals(s:errno(), 0)
end

timeout_group.test_non_socket = function(cg)
    local s, option = cg.sock, cg.params.option
    cg.sock = nil
    t.assert(s:close())
    cg.file = assert(fio.open('/dev/null', {'O_RDONLY'}))
    s = socket.from_fd(cg.file.fh)
    cg.sock = s

    t.assert_equals(s:setsockopt('SOL_SOCKET', option, 1.5), false)
    t.assert_equals(s:errno(), errno.ENOTSOCK)
    -- Leave a different socket error to check that the getter replaces it.
    t.assert_equals(s:setsockopt('SOL_SOCKET', option, -1), false)
    t.assert_equals(s:errno(), errno.EINVAL)
    t.assert_is(s:getsockopt('SOL_SOCKET', option), nil)
    t.assert_equals(s:errno(), errno.ENOTSOCK)
end
