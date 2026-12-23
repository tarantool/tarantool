local fio = require('fio')
local socket = require('socket')
local fiber = require('fiber')
local treegen = require('luatest.treegen')
local justrun = require('luatest.justrun')
local t = require('luatest')

local g = t.group()

g.test_fatal_is_copied_to_stderr_once = function()
    local dir = treegen.prepare_directory({}, {})
    local socket_path = fio.pathjoin(dir, 'socket')
    local sock = socket('AF_UNIX', 'SOCK_DGRAM', 0)
    t.assert(sock:bind('unix/', socket_path))
    treegen.write_file(dir, 'script.lua', string.format([[
        local ffi = require('ffi')
        require('log').cfg{log = 'syslog:server=unix:%s'}
        ffi.C._say(ffi.C.S_FATAL, nil, 0, nil, 'syslog fatal marker')
        os.exit(0)
    ]], socket_path))

    local res = justrun.tarantool(dir, {}, {'script.lua'},
                                  {nojson = true, stderr = true})
    sock:close()
    t.assert_equals(res.exit_code, 0, res.stderr)
    local _, count = res.stderr:gsub('F> syslog fatal marker', '')
    t.assert_equals(count, 1, res.stderr)
end

g.test_gh_11840_no_recursive_reconnect = function()
    local dir = treegen.prepare_directory({}, {})
    local socket_path = fio.pathjoin(dir, 'socket')
    local socket = socket('AF_UNIX', 'SOCK_DGRAM', 0)
    socket:bind('unix/', socket_path)

    local script = string.format([[
        local log = require('log')
        box.cfg{
            log = 'syslog:server=unix:%s',
            log_level = 'debug',
        }
        -- Logging should not cause stack overflow. This or
        -- that is done during recovery.
        log.info('Бу!')
        log.info('Испугался?')
        os.exit(0)
    ]], socket_path)
    treegen.write_file(dir, 'script.lua', script)

    fiber.create(function()
        socket:readable()
        socket:close()
    end)

    local res = justrun.tarantool(dir, {}, {'script.lua'},
                                  {nojson = true, stderr = true})
    t.assert_equals(res.exit_code, 0, res.stderr)
end

g.test_gh_14079_no_buffer_overflow_at_escaping = function()
    local dir = treegen.prepare_directory({}, {})
    local socket_path = fio.pathjoin(dir, 'socket')
    local socket = socket('AF_UNIX', 'SOCK_DGRAM', 0)
    socket:bind('unix/', socket_path)

    local buf_size = 16 * 1024
    local script = string.format([[
        local log = require('log')
        box.cfg{
            log = 'syslog:server=unix:%s',
            log_level = 'debug',
        }

        local buf_size = %u

        -- Buffer size is used as a base while composing the messages below.
        -- Internally, every message is prepended with a non-empty prefix
        -- (timestamp, module name, etc.) and is applied with escaping
        -- that might extend it as well, hence all of them surely exceed
        -- the size of buffer.

        -- Check is done for various tail characters ('tail character' here
        -- means the last character of original message that does fit into
        -- the buffer). Note, that if such a character is escapable one, i.e.
        -- it is turned into multiple characters, the variations of the
        -- original message are sent as well to make sure that one of them ends
        -- exactly at the buffer boundary.

        local unescapable_char = 'a'
        local msg = string.rep(unescapable_char, buf_size)
        log.info(msg)

        local escapable_as_2char = '\n'
        msg = string.rep(escapable_as_2char, buf_size)
        for i = 0, 1 do
            log.info(string.rep(unescapable_char, i) .. msg)
        end

        local escapable_as_6char = '\001'
        msg = string.rep(escapable_as_6char, buf_size)
        for i = 0, 5 do
            log.info(string.rep(unescapable_char, i) .. msg)
        end

        os.exit(0)
    ]], socket_path, buf_size)
    treegen.write_file(dir, 'script.lua', script)

    local res = justrun.tarantool(dir, {}, {'script.lua'},
                                  {nojson = true, stderr = true})
    socket:close()
    t.assert_equals(res.exit_code, 0, res.stderr)
end
