local socket = require('socket')
local fio = require('fio')
local json = require('json')
local treegen = require('luatest.treegen')
local justrun = require('luatest.justrun')
local server = require('luatest.server')
local t = require('luatest')

local VARDIR = fio.abspath(os.getenv('VARDIR') or 'test/var')
local SOCK_PATH = fio.pathjoin(VARDIR, 'syslog.sock')

-- The priority is composed of the default facility (local7)
-- and the warn level.
local PRIORITY_WARN = 188

local function bind_socket()
    local sock = socket('AF_UNIX', 'SOCK_DGRAM', 0)
    t.assert(sock)
    fio.unlink(SOCK_PATH)
    t.assert(sock:bind('unix/', SOCK_PATH))
    return sock
end

local function read_log(sock)
    return sock:recv(16 * 1024)
end

local function log_pattern_5424(priority, identity, pid, message)
    -- The timestamp is in the local timezone.
    local datetime_pattern = '%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d%d%d' ..
                             '[%-%+]%d%d:%d%d'
    -- The hostname may contain pattern magic characters.
    local hostname = box.info.hostname:gsub('%W', '%%%0')
    return string.format('^<%d>1 %s %s %s %s %%- %%- main/.* %%a> %s$',
                         priority, datetime_pattern, hostname, identity,
                         pid or '%d+', message)
end

local function log_pattern_3164(priority, identity, pid, message)
    -- Month day is space padded, thus a bit odd pattern here.
    local datetime_pattern = '%a+ +%d%d? %d%d:%d%d:%d%d'
    return string.format('^<%d>%s %s%%[%s%%]: main/.* W> %s$',
                         priority, datetime_pattern, identity, pid or '%d+',
                         message)
end

local g1 = t.group('initial_box_cfg')

g1.before_all(function(cg)
    cg.sock = bind_socket()
end)

g1.after_all(function(cg)
    cg.sock:close()
    fio.unlink(SOCK_PATH)
end)

g1.test_initial_cfg_invalid = function()
    treegen.add_template('^box_cfg_invalid%.lua$', [[
        local json = require('json')
        box.cfg(json.decode('<cfg>'))
        os.exit(0)
    ]])
    treegen.add_template('^log_cfg_invalid%.lua$', [[
        local log = require('log')
        local json = require('json')
        log.cfg(json.decode('<cfg>'))
        os.exit(0)
    ]])

    local function check(template, params)
        local dir = treegen.prepare_directory(
                        {template}, {cfg = json.encode(params.cfg)})
        local result = justrun.tarantool(dir, {}, {template},
                                         {nojson = true, stderr = true})
        t.assert_not_equals(result.exit_code, 0)
        t.assert_str_contains(result.stderr, params.error_msg)
    end

    local function check_template(template)
        check(template, {
            cfg = {log = 'syslog:server=unix:555,format=foo'},
            error_msg = "Incorrect value for option 'log': bad syslog " ..
                        "format option 'foo'",
        })
        check(template, {
            cfg = {log = 'syslog:server=unix:555,format=rfc5424,identity='},
            error_msg = "Incorrect value for option 'log': syslog " ..
                        "identity should not be empty when syslog " ..
                        "format is RFC 5424",
        })
        check(template, {
            cfg = {log = 'syslog:server=unix:555,format=rfc5424,identity=й'},
            error_msg = "Incorrect value for option 'log': syslog " ..
                        "identity should consist only of printable " ..
                        "US ASCII characters when syslog format is " ..
                        "RFC 5424",
        })
        check(template, {
            cfg = {
                log = 'syslog:server=unix:555,format=rfc5424,identity=' ..
                      string.rep('x', 49),
            },
            error_msg = "Incorrect value for option 'log': syslog " ..
                        "identity length should not exceed 48 when " ..
                        "syslog format is RFC 5424",
        })
    end

    check_template('box_cfg_invalid.lua')
    check_template('log_cfg_invalid.lua')
end

g1.test_initial_cfg = function(cg)
    treegen.add_template('^log_cfg%.lua$', [[
        local log = require('log')
        local json = require('json')

        local cfg = json.decode('<cfg>')
        log.cfg(cfg)

        print(json.encode(log.cfg))
        log.warn('xxx')

        os.exit(0)
    ]])
    treegen.add_template('^box_cfg%.lua$', [[
        local log = require('log')
        local json = require('json')

        local cfg = json.decode('<cfg>')
        box.cfg(cfg)

        print(json.encode(box.cfg))
        log.warn('xxx')

        os.exit(0)
    ]])

    local function check(template, syslog_format)
        local log_str = string.format('syslog:server=unix:%s,identity=tt',
                                      SOCK_PATH)
        if syslog_format ~= nil then
            log_str = log_str .. string.format(',format=%s', syslog_format)
        end
        local cfg = {
            log = log_str,
        }
        cfg[template == 'box_cfg.lua' and 'log_level' or 'level'] = 'warn'
        local dir = treegen.prepare_directory({template},
                                              {cfg = json.encode(cfg)})
        local result = justrun.tarantool(dir, {}, {template}, {stderr = true})
        t.assert_equals(result.exit_code, 0, result.stderr)

        if syslog_format == 'rfc5424' then
            local pattern = log_pattern_5424(PRIORITY_WARN, 'tt', nil, 'xxx')
            t.assert_str_matches(read_log(cg.sock), pattern)
        else
            assert(syslog_format == nil or syslog_format == 'rfc3164')
            local pattern = log_pattern_3164(PRIORITY_WARN, 'tt', nil, 'xxx')
            t.assert_str_matches(read_log(cg.sock), pattern)
        end
    end

    local function check_template(template)
        check(template)
        check(template, 'rfc3164')
        check(template, 'rfc5424')
    end

    check_template('box_cfg.lua')
    check_template('log_cfg.lua')
end

local g2 = t.group('identity', {
    {},
    {identity = 'my_identity'},
    {identity = string.rep('x', 48)},
})

g2.before_all(function(cg)
    cg.sock = bind_socket()
    local log_str = string.format('syslog:server=unix:%s,format=rfc5424',
                                  SOCK_PATH)
    if cg.params.identity then
        log_str = log_str .. string.format(',identity=%s', cg.params.identity)
    end
    cg.server = server:new({
        box_cfg = {
            log = log_str,
            log_level = 'warn',
        },
    })
    cg.server:start()
end)

g2.after_all(function(cg)
    cg.server:drop()
    cg.sock:close()
    fio.unlink(SOCK_PATH)
end)

g2.test_identity = function(cg)
    cg.server:exec(function()
        require('log').warn('xxx')
    end)
    local identity = cg.params.identity or 'tarantool'
    local pattern = log_pattern_5424(PRIORITY_WARN, identity,
                                     cg.server.process.pid, 'xxx')
    t.assert_str_matches(read_log(cg.sock), pattern)
end

local g3 = t.group('priority', {{}, {facility = 'daemon'}})

g3.before_all(function(cg)
    cg.sock = bind_socket()
    local log = string.format('syslog:server=unix:%s,format=rfc5424', SOCK_PATH)
    if cg.params.facility then
        log = log .. string.format(',facility=%s', cg.params.facility)
    end
    cg.server = server:new({
        box_cfg = {
            log = log,
            log_level = 'warn',
        },
    })
    cg.server:start()
end)

g3.after_all(function(cg)
    cg.server:drop()
    cg.sock:close()
    fio.unlink(SOCK_PATH)
end)

g3.test_priority = function(cg)
    cg.server:exec(function()
        require('log').warn('xxx')
    end)
    local priority = cg.params.facility and 28 or PRIORITY_WARN
    local pattern = log_pattern_5424(priority, 'tarantool',
                                     cg.server.process.pid, 'xxx')
    t.assert_str_matches(read_log(cg.sock), pattern)
    cg.server:exec(function()
        require('log').error('xxx')
    end)
    local priority = cg.params.facility and 27 or 187
    local pattern = log_pattern_5424(priority, 'tarantool',
                                     cg.server.process.pid, 'xxx')
    t.assert_str_matches(read_log(cg.sock), pattern)
end
