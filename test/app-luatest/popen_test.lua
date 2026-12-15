local buffer = require('buffer')
local ffi = require('ffi')
local popen = require('popen')
local t = require('luatest')

local g = t.group()

local TARANTOOL_PATH = arg[-1]

ffi.cdef([[
    int pipe(int pipefd[2]);
]])

local signal_setup = [[
    local ffi = require('ffi')
    local popen = require('popen')
    ffi.cdef('typedef void (*popen_test_handler_t)(int);')
    ffi.cdef('popen_test_handler_t signal(int, popen_test_handler_t);')
    local sig = popen.signal
    local ignore = ffi.cast('popen_test_handler_t', 1)
    local function set_signal(signo, handler)
        local old = ffi.C.signal(signo, handler)
        assert(old ~= ffi.cast('popen_test_handler_t', -1))
    end
]]

local function run_with_startup_signals(setup, script)
    local launcher = signal_setup .. setup .. ([[
        local ph = assert(popen.new({arg[-1], '-e', %q}, {
            restore_signals = false,
        }))
        local status = assert(ph:wait())
        ph:close()
        assert(status.exit_code == 0, require('json').encode(status))
    ]]):format(signal_setup .. script)
    local ph = assert(popen.new({TARANTOOL_PATH, '-e', launcher}))
    local status, err = ph:wait()
    ph:close()
    t.assert_covers(assert(status, err), {state = 'exited', exit_code = 0})
end

g.test_restore_sigpipe = function()
    -- Make sure Tarantool itself is the process that ignores SIGPIPE.
    run_with_startup_signals('set_signal(sig.SIGPIPE, nil)\n', [[
        local argv = {'/bin/sh', '-c', 'kill -PIPE $$; exit 0'}
        local ph = assert(popen.new(argv))
        local status = assert(ph:wait())
        ph:close()
        assert(status.signo == sig.SIGPIPE, require('json').encode(status))

        ph = assert(popen.new(argv, {restore_signals = false}))
        status = assert(ph:wait())
        ph:close()
        assert(status.exit_code == 0, require('json').encode(status))
    ]])
end

g.test_restore_startup_signal_dispositions = function()
    run_with_startup_signals([[
        set_signal(sig.SIGINT, ignore)
        set_signal(sig.SIGPIPE, ignore)
        set_signal(sig.SIGVTALRM, nil)
    ]], [[
        -- Change both dispositions after startup; restore_signals uses the
        -- startup dispositions instead. SIGPIPE is restored separately.
        set_signal(sig.SIGINT, nil)
        set_signal(sig.SIGVTALRM, ignore)
        local command = 'kill -INT $$; kill -PIPE $$; kill -VTALRM $$; exit 0'
        local ph = assert(popen.new({'/bin/sh', '-c', command}))
        local status = assert(ph:wait())
        ph:close()
        assert(status.signo == sig.SIGVTALRM, require('json').encode(status))
    ]])
end

g.test_inherit_fds = function()
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds": ' ..
        'expected table or nil, got number',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = 0})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds": ' ..
        'expected table or nil, got string',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = 'foo'})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds[1]": ' ..
        'expected nonnegative integer, got string',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = {'foo'}})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds[2]": ' ..
        'expected nonnegative integer, got number',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = {0, 1.5}})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds[3]": ' ..
        'expected nonnegative integer, got number',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = {0, 1, 1e100}})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds[3]": ' ..
        'expected nonnegative integer, got number',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = {0, 1, -1e100}})
    t.assert_error_msg_equals(
        'popen.new: wrong parameter "opts.inherit_fds[4]": ' ..
        'expected nonnegative integer, got number',
        popen.new, {TARANTOOL_PATH}, {inherit_fds = {0, 1, 2, -1}})

    local fds = ffi.new('int[2]')
    t.assert_equals(ffi.C.pipe(fds), 0)

    local msg = 'foobar'
    local script = string.format([[require('ffi').C.write(%d, '%s', %d)]],
                                 fds[1], msg, #msg)
    local ph = popen.new({TARANTOOL_PATH, '-e', script},
                         {close_fds = true, inherit_fds = {fds[1]}})
    t.assert_equals(ffi.C.close(fds[1]), 0)
    t.assert_covers(ph:wait(), {exit_code = 0})

    local ibuf = buffer.ibuf()
    t.assert_equals(ffi.C.read(fds[0], ibuf:reserve(#msg), #msg), #msg)
    t.assert_equals(ffi.C.close(fds[0]), 0)
    t.assert_equals(ffi.string(ibuf.rpos, #msg), msg)
    ibuf:recycle()
end

g.test_popen_is_closed = function()
    local ph = popen.shell('true')

    -- Check that status can be seen if 'is_closed()' returns 'false'.
    t.assert_equals(ph:is_closed(), false)
    t.assert_equals(type(ph.status.state), 'string')
    t.assert_equals(type(ph:info().status.state), 'string')

    -- Check the error description for an invalid argument to the 'is_closed()'
    -- when the handle is alive.
    local exp_err = {
        type = 'IllegalParams',
        message = 'Bad params, use: ph:is_closed()',
    }
    t.assert_error_covers(exp_err, ph.is_closed)

    -- Check that 'is_closed()' works properly when handle is closed.
    --
    -- Note: on macOS ph:close() may return (nil, err).
    -- popen.shell() enables setsid/group_signal, so close() kills the
    -- process group. If the group is already dead, macOS may report EPERM.
    --
    -- This is not a real failure: the handle is closed and resources are
    -- released, so we don't check the result of ph:close().
    ph:close()
    t.assert_equals(ph:is_closed(), true)

    -- Check the error description for an invalid argument to the 'is_closed()'
    -- when the handle is closed.
    t.assert_error_covers(exp_err, ph.is_closed)

    -- Check that status cannot be seen if 'is_closed()' returns 'true'.
    exp_err = {
        type = 'IllegalParams',
        message = 'Attempt to index a closed popen handle',
    }
    t.assert_error_covers(exp_err, ph.__index, ph, 'status')

    exp_err = {
        type = 'IllegalParams',
        message = 'popen: attempt to operate on a closed handle',
    }
    t.assert_error_covers(exp_err, ph.info, ph)
end

-- popen.new({}) fails with a proper diagnostic (gh-4913).
g.test_new_no_command = function()
    local exp_err = {
        type = 'IllegalParams',
        message = 'popen: no command to run',
    }
    t.assert_error_covers(exp_err, popen.new, {})
end

-- gh-4914: popen's .command must quote empty arguments, not just
-- multiword ones, so that they stay visible in the rendered
-- command line.
g.test_command_quote_empty_args = function()
    local cases = {
        -- Empty arguments are quoted.
        {
            argv = {'/usr/bin/printf', '%s', ''},
            exp_command = "/usr/bin/printf %s ''",
        },
        -- Non-empty single-word arguments stay unquoted.
        {
            argv = {'/usr/bin/printf', '%s', 'foo'},
            exp_command = '/usr/bin/printf %s foo',
        },
        -- Multiword arguments are still quoted.
        {
            argv = {'/usr/bin/printf', '%s', 'a b'},
            exp_command = "/usr/bin/printf %s 'a b'",
        },
    }

    for _, case in ipairs(cases) do
        local ph = popen.new(case.argv, {
            stdout = popen.opts.DEVNULL,
            stderr = popen.opts.DEVNULL,
        })
        t.assert_equals(ph.command, case.exp_command)
    end
end

g.test_setsid = function()
    local script = [[
        local ffi = require('ffi')
        ffi.cdef('int getpid(void); int getsid(int pid);')
        assert(ffi.C.getsid(0) == ffi.C.getpid(), 'child is not session leader')
    ]]
    local argv = {TARANTOOL_PATH, '-e', script}
    local ph = assert(popen.new(argv, {setsid = true}))
    local status, err = ph:wait({timeout = 5})
    ph:close()
    t.assert_covers(assert(status, err), {exit_code = 0})
end
