local ffi = require('ffi')
local fiber = require('fiber')
local fio = require('fio')
local t = require('luatest')
local justrun = require('luatest.justrun')
local treegen = require('luatest.treegen')

pcall(ffi.cdef, [[
    int getpid(void);
]])

local g = t.group('ctest_hang_log_pipe')

local function read_file(path)
    local f = io.open(path, 'r')
    if f == nil then
        return nil
    end
    local data = f:read('*a')
    f:close()
    return data
end

local function get_child_pids(pid)
    local res = {}
    local children = read_file(
        string.format('/proc/%d/task/%d/children', pid, pid))
    if children ~= nil then
        for p in children:gmatch('%d+') do
            table.insert(res, tonumber(p))
        end
        return res
    end

    local entries = fio.listdir('/proc')
    if entries == nil then
        return res
    end
    for _, name in ipairs(entries) do
        local child_pid = tonumber(name)
        if child_pid ~= nil then
            local stat = read_file('/proc/' .. name .. '/stat')
            if stat ~= nil then
                local _, _, _, ppid =
                    stat:match('^(%d+) %(.*%) (%a) (%d+)')
                if tonumber(ppid) == pid then
                    table.insert(res, child_pid)
                end
            end
        end
    end
    return res
end

local function collect_descendants(pid)
    local res = {}
    local queue = {pid}
    local i = 1
    while i <= #queue do
        local parent = queue[i]
        i = i + 1
        for _, child in ipairs(get_child_pids(parent)) do
            table.insert(res, child)
            table.insert(queue, child)
        end
    end
    return res
end

-- Return the access mode of the descriptor: 0 for read-only, 1 for
-- write-only and 2 for read-write.
local function get_fd_access(pid, fd)
    local data = read_file(string.format('/proc/%d/fdinfo/%d', pid, fd))
    if data == nil then
        return nil
    end
    local flags = data:match('flags:%s*(%d+)')
    if flags == nil then
        return nil
    end
    return tonumber(flags, 8) % 4
end

local function get_pipe_targets(pid)
    local res = {}
    local fds = fio.listdir('/proc/' .. pid .. '/fd') or {}
    for _, name in ipairs(fds) do
        local fd = tonumber(name)
        if fd ~= nil then
            local target = fio.readlink(
                string.format('/proc/%d/fd/%d', pid, fd))
            if target ~= nil and target:match('^pipe:%[') then
                res[target] = true
            end
        end
    end
    return res
end

local function check_fds(pid, parent_pipes)
    local pipes = {}
    local details = {}
    local errors = {}
    local fds = fio.listdir('/proc/' .. pid .. '/fd') or {}
    for _, name in ipairs(fds) do
        local fd = tonumber(name)
        if fd ~= nil then
            local target = fio.readlink(
                string.format('/proc/%d/fd/%d', pid, fd))
            local access = get_fd_access(pid, fd)
            table.insert(details, string.format('%d->%s(flags=%s)',
                                                fd, tostring(target),
                                                tostring(access)))
            if target ~= nil and parent_pipes[target] and
               access ~= nil then
                pipes[target] = pipes[target] or {read = 0, write = 0}
                if access == 0 then
                    pipes[target].read = pipes[target].read + 1
                elseif access == 1 or access == 2 then
                    pipes[target].write = pipes[target].write + 1
                end
            end
        end
    end

    local read_fds = 0
    for target, modes in pairs(pipes) do
        read_fds = read_fds + modes.read
        if modes.read > 0 and modes.write > 0 then
            table.insert(errors, string.format(
                'pipe %s is open for both reading and writing', target))
        end
        if modes.read > 1 then
            table.insert(errors, string.format(
                'pipe %s has %d read descriptors', target, modes.read))
        end
    end
    if read_fds > 1 then
        table.insert(errors, string.format(
            '%d read-only pipe descriptors are inherited', read_fds))
    end
    local cmdline = read_file('/proc/' .. pid .. '/cmdline') or ''
    cmdline = cmdline:gsub('%z', ' ')
    return errors, cmdline, table.concat(details, ', ')
end

--
-- The log pipe child must not inherit both ends of a pipe or a duplicate
-- of its stdin. Otherwise, when the logger blocks on writing to a full
-- pipe, it keeps the read end open itself, never gets SIGPIPE/EPIPE and
-- keeps the output descriptors of the test runner open after the parent
-- exits. An external test runner, such as CTest, waits for EOF forever.
--
g.test_log_pipe_child_does_not_hold_output = function()
    t.skip_if(not fio.path.exists('/proc/self/fd'), 'requires procfs')

    local pid = ffi.C.getpid()
    local parent_pipes = get_pipe_targets(pid)
    local children
    -- A freshly forked child inherits the parent's cmdline and descriptors
    -- until it execs the logger command, so wait for it to exec.
    for _ = 1, 500 do
        children = {}
        for _, child in ipairs(collect_descendants(pid)) do
            local cmdline = read_file('/proc/' .. child .. '/cmdline')
            if cmdline ~= nil then
                cmdline = cmdline:gsub('%z', ' ')
                if cmdline:find('/dev/fd/', 1, true) ~= nil then
                    table.insert(children, child)
                end
            end
        end
        if #children > 0 then
            break
        end
        fiber.sleep(0.01)
    end
    t.assert(#children > 0, 'log pipe child is not found')
    for _, child in ipairs(children) do
        local errors, cmdline, details = check_fds(child, parent_pipes)
        t.assert_equals(errors, {}, string.format(
            'log pipe child pid %d (%s) has bad descriptors: %s',
            child, cmdline, details))
    end
end

local probe_script = [=[
#!/bin/sh
dev_fd_path=$1
extra_fd=$2

stdin_target=$(readlink /proc/self/fd/0)
stdin_copies=0
for f in /proc/self/fd/*; do
    if [ "$(readlink "$f")" = "$stdin_target" ]; then
        stdin_copies=$((stdin_copies + 1))
    fi
done

if [ -e "/proc/self/fd/$extra_fd" ]; then
    extra_fd_open=1
else
    extra_fd_open=0
fi

echo devfd > "$dev_fd_path"
echo redirect

echo "$stdin_copies $extra_fd_open" > probe_status
exec cat > /dev/null
]=]

local main_script = [=[
local bit = require('bit')
local ffi = require('ffi')
local fiber = require('fiber')
local fio = require('fio')
local json = require('json')
local log = require('log')

pcall(ffi.cdef, [[
    int fcntl(int fd, int cmd, ...);
]])

local F_DUPFD = 0
local F_GETFD = 1
local FD_CLOEXEC = 1

local base = assert(fio.open('/dev/null', {'O_RDONLY'}))
local extra_fd = tonumber(ffi.C.fcntl(base.fh, F_DUPFD,
                                     ffi.cast('int', 100)))
base:close()
assert(extra_fd >= 100, 'failed to dup extra fd')

local redirect_target = assert(fio.open('redirect_target',
    {'O_WRONLY', 'O_CREAT', 'O_TRUNC'}, tonumber('644', 8)))
local redirect_fd = tonumber(redirect_target.fh)
assert(redirect_fd >= 3 and redirect_fd <= 9,
       'failed to get single-digit redirect fd')

local dev_target = assert(fio.open('dev_fd_target',
    {'O_WRONLY', 'O_CREAT', 'O_TRUNC'}, tonumber('644', 8)))
local dev_fd = tonumber(ffi.C.fcntl(dev_target.fh, F_DUPFD,
                                    ffi.cast('int', 100)))
dev_target:close()
assert(dev_fd >= 100, 'failed to dup dev fd')

local cmd = string.format('| sh probe.sh /proc/self/fd/%d %d >&%d',
                          dev_fd, extra_fd, redirect_fd)
log.cfg{log = cmd, nonblock = true}

local stdin_copies
local extra_fd_open
for _ = 1, 100 do
    local f = io.open('probe_status', 'r')
    if f ~= nil then
        local data = f:read('*a') or ''
        f:close()
        stdin_copies, extra_fd_open = data:match('(%d+) (%d+)')
        if stdin_copies ~= nil then
            break
        end
    end
    fiber.sleep(0.01)
end
assert(stdin_copies ~= nil, 'probe status is not available')

local function read_file(path)
    local f = io.open(path, 'r')
    if f == nil then
        return ''
    end
    local data = f:read('*a') or ''
    f:close()
    return data
end

local dev_fd_ok = read_file('dev_fd_target'):find('devfd', 1, true) ~= nil
local redirect_ok =
    read_file('redirect_target'):find('redirect', 1, true) ~= nil
redirect_target:close()

local pipe_fds = 0
local cloexec_ok = false
for _, name in ipairs(fio.listdir('/proc/self/fd') or {}) do
    local fd = tonumber(name)
    if fd ~= nil and fd > 2 then
        local target = fio.readlink('/proc/self/fd/' .. name)
        if target ~= nil and target:match('^pipe:%[') then
            pipe_fds = pipe_fds + 1
            local flags = ffi.C.fcntl(fd, F_GETFD,
                                      ffi.cast('int', 0))
            if flags >= 0 and bit.band(flags, FD_CLOEXEC) ~= 0 then
                cloexec_ok = true
            end
        end
    end
end
cloexec_ok = cloexec_ok and pipe_fds == 1

print(json.encode({
    stdin_copies = tonumber(stdin_copies),
    extra_fd_open = tonumber(extra_fd_open),
    dev_fd_ok = dev_fd_ok,
    redirect_ok = redirect_ok,
    cloexec_ok = cloexec_ok,
}))
io.stdout:flush()
os.exit(0)
]=]

g.test_log_pipe_child_fds = function()
    t.skip_if(not fio.path.exists('/proc/self/fd'), 'requires procfs')
    local dir = treegen.prepare_directory({}, {})
    treegen.write_file(dir, 'probe.sh', probe_script)
    treegen.write_file(dir, 'main.lua', main_script)

    local res = justrun.tarantool(dir, {}, {'main.lua'}, {stderr = true})
    t.assert_equals(res.exit_code, 0, res.stderr)
    local result = res.stdout[1]
    t.assert_equals(result.stdin_copies, 1,
        'log pipe child keeps a single copy of its stdin')
    t.assert_equals(result.extra_fd_open, 0,
        'log pipe child does not inherit unrelated descriptors')
    t.assert_equals(result.dev_fd_ok, true,
        'log pipe child keeps descriptor referenced via /proc/self/fd/N')
    t.assert_equals(result.redirect_ok, true,
        'log pipe child keeps descriptor referenced via >&N')
    t.assert_equals(result.cloexec_ok, true,
        'log pipe write end is close-on-exec')
end
