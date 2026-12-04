local fio = require('fio')
local socket = require('socket')
local t = require('luatest')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local VARDIR = fio.abspath(os.getenv('VARDIR') or 'test/var')
local SOCK_PATH = fio.pathjoin(VARDIR, 'gh_13795_syslog.sock')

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

local function log_pattern_5424(identity, pid, message)
    -- The timestamp is in the local timezone.
    local datetime_pattern = '%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d%d%d' ..
                             '[%-%+]%d%d:%d%d'
    -- The hostname may contain pattern magic characters.
    local hostname = box.info.hostname:gsub('%W', '%%%0')
    return string.format('^<%d>1 %s %s %s %s %%- %%- main/.* %%a> %s$',
                         PRIORITY_WARN, datetime_pattern, hostname, identity,
                         pid, message)
end

local function log_pattern_3164(identity, pid, message)
    -- Month day is space padded, thus a bit odd pattern here.
    local datetime_pattern = '%a+ +%d%d? %d%d:%d%d:%d%d'
    return string.format('^<%d>%s %s%%[%d%%]: main/.* %%a> %s$',
                         PRIORITY_WARN, datetime_pattern, identity, pid,
                         message)
end

local function make_config(params)
    local builder = cbuilder:new()
        :add_instance('i001', {})
        :set_global_option('log.to', 'syslog')
        :set_global_option('log.syslog.server', ('unix:%s'):format(SOCK_PATH))
        :set_global_option('log.level', 'warn')
    if params.format ~= nil then
        builder = builder:set_global_option('log.syslog.format',
                                            params.format)
    end
    return builder:config()
end

local g = t.group('initial_cfg', {
    {},
    {format = 'rfc3164'},
    {format = 'rfc5424'},
})

g.before_all(function(cg)
    cg.sock = bind_socket()
    cg.cluster = cluster:new(make_config(cg.params))
    cg.cluster:start()
end)

g.after_all(function(cg)
    cg.cluster:drop()
    cg.sock:close()
    fio.unlink(SOCK_PATH)
end)

g.test_initial_cfg = function(cg)
    local format = cg.params.format or 'rfc3164'
    cg.cluster['i001']:exec(function(format)
        local config = require('config')
        t.assert_equals(config:get('log.syslog.format'), format)
    end, {format})

    cg.cluster['i001']:exec(function()
        require('log').warn('xxx')
    end)
    local logline = read_log(cg.sock)
    local pid = cg.cluster['i001'].process.pid
    if format == 'rfc5424' then
        local pattern = log_pattern_5424('tarantool', pid, 'xxx')
        t.assert_str_matches(logline, pattern)
    else
        assert(format == 'rfc3164')
        local pattern = log_pattern_3164('tarantool', pid, 'xxx')
        t.assert_str_matches(logline, pattern)
    end
end
