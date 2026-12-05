--
-- Generates the data of a replica set whose synchronous queue changed its
-- owner twice: n1 was promoted, then n2 was. To be run by Tarantool 3.10.0:
--
--     tarantool gen.lua
--
-- The results are the directories of the instances next to the script:
-- - n1: the initial snapshot and an xlog with both PROMOTEs;
-- - n3: a snapshot made after both PROMOTEs. The xlog older than the snapshot
--   is not needed and is to be deleted;
-- - n2: not needed, to be deleted.
--
local fiber = require('fiber')
local fio = require('fio')
local net = require('net.box')
local popen = require('popen')

local TARANTOOL_PATH = fio.abspath(arg[-1])
local SCRIPT_PATH = fio.abspath(arg[0])
local WORK_DIR = fio.dirname(SCRIPT_PATH)
local SOCKET_NAME = 'node.sock'
local TIMEOUT = 60
local NAMES = {'n1', 'n2', 'n3'}
local REPLICASET_UUID = 'aaaaaaaa-0000-4000-8000-000000000000'
local INSTANCE_UUIDS = {
    n1 = '11111111-0000-4000-8000-000000000001',
    n2 = '22222222-0000-4000-8000-000000000002',
    n3 = '33333333-0000-4000-8000-000000000003',
}

--
-- An instance. Its working directory is its own one, the sockets of the
-- peers are reached from it by relative paths: an absolute path of a unix
-- socket can easily be too long.
--
if arg[1] ~= nil then
    local name = arg[1]
    local dir = fio.pathjoin(WORK_DIR, name)
    fio.mktree(dir)
    local replication = {}
    for _, peer in ipairs(NAMES) do
        table.insert(replication,
                     ('unix/:./../%s/%s'):format(peer, SOCKET_NAME))
    end
    box.cfg{
        work_dir = dir,
        listen = 'unix/:./' .. SOCKET_NAME,
        instance_uuid = INSTANCE_UUIDS[name],
        replicaset_uuid = REPLICASET_UUID,
        replication = replication,
        replication_synchro_quorum = 2,
        replication_synchro_timeout = TIMEOUT,
        election_mode = 'off',
        checkpoint_count = 1,
    }
    -- The script drives the instances as a guest. One grant is enough, it
    -- gets replicated.
    if name == 'n1' then
        box.ctl.wait_rw(TIMEOUT)
        box.schema.user.grant('guest', 'super', nil, nil,
                              {if_not_exists = true})
    end
    return
end

--
-- The script itself.
--
local children = {}
local conns = {}

local function wait_until(what, cond)
    local deadline = fiber.clock() + TIMEOUT
    while true do
        local ok, res = pcall(cond)
        if ok and res then
            return
        end
        for name, child in pairs(children) do
            if child:info().status.state ~= popen.state.ALIVE then
                error(name .. ' has exited')
            end
        end
        if fiber.clock() > deadline then
            error(('Timed out: %s, the last result: %s'):format(
                  what, tostring(res)))
        end
        fiber.sleep(0.05)
    end
end

local function exec(name, code, ...)
    return conns[name]:eval(code, {...}, {timeout = TIMEOUT})
end

-- The vclock without the local component.
local function get_vclock(name)
    local vclock = exec(name, 'return box.info.vclock')
    vclock[0] = nil
    return vclock
end

local function is_table_equal(a, b)
    for k, v in pairs(a) do
        if b[k] ~= v then
            return false
        end
    end
    for k, v in pairs(b) do
        if a[k] ~= v then
            return false
        end
    end
    return true
end

local function wait_sync()
    wait_until('the instances are in sync', function()
        local vclock = get_vclock(NAMES[1])
        for i = 2, #NAMES do
            if not is_table_equal(vclock, get_vclock(NAMES[i])) then
                return false
            end
        end
        return true
    end)
end

local function run()
    fio.chdir(WORK_DIR)
    for _, name in ipairs(NAMES) do
        children[name] = popen.new({TARANTOOL_PATH, SCRIPT_PATH, name})
        print(('Started %s, pid %d'):format(name, children[name].pid))
    end
    for _, name in ipairs(NAMES) do
        wait_until(name .. ' is reachable as a guest', function()
            local conn = net.connect(('unix/:./%s/%s'):format(
                name, SOCKET_NAME), {connect_timeout = 1})
            if not pcall(conn.eval, conn, 'return true') then
                conn:close()
                return false
            end
            conns[name] = conn
            return true
        end)
    end
    for _, name in ipairs(NAMES) do
        wait_until(name .. ' follows the others', function()
            return exec(name, [[
                local count = 0
                for _, replica in pairs(box.info.replication) do
                    if replica.upstream ~= nil then
                        if replica.upstream.status ~= 'follow' then
                            return false
                        end
                        count = count + 1
                    end
                end
                return count == 2 and not box.info.ro
            ]])
        end)
    end
    wait_sync()

    exec('n1', [[
        box.ctl.promote()
        box.schema.space.create('s', {is_sync = true}):create_index('p')
        box.space.s:replace{1}
    ]])
    wait_sync()
    exec('n2', [[
        box.ctl.promote()
        box.space.s:replace{2}
    ]])
    wait_sync()
    for _, name in ipairs(NAMES) do
        local owner, term = exec(name, [[
            return box.info.synchro.queue.owner, box.info.synchro.queue.term
        ]])
        print(('%s: the queue owner is %d, the term is %d'):format(
              name, owner, term))
    end
    exec('n3', 'box.snapshot()')
end

local ok, err = pcall(run)
for _, name in ipairs(NAMES) do
    if conns[name] ~= nil then
        pcall(conns[name].close, conns[name])
    end
    if children[name] ~= nil then
        children[name]:signal(popen.signal.SIGTERM)
        children[name]:wait()
        children[name]:close()
    end
end
if not ok then
    print('Failed: ' .. tostring(err))
    os.exit(1)
end
for _, name in ipairs(NAMES) do
    print(name .. ':')
    for _, path in ipairs(fio.listdir(fio.pathjoin(WORK_DIR, name))) do
        print('    ' .. path)
    end
end
os.exit(0)
