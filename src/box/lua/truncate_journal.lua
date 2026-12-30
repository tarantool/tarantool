-- box.ctl.truncate_journal() drops the transactions that the leader
-- doesn't have, so the instance can follow it after a split-brain. It
-- works like logrotate: the files with these transactions go to a backup
-- directory and the instance exits. After a restart it recovers from the
-- remaining files and gets the rest from the leader. If too little would
-- remain, all the data files are moved and the instance joins the leader
-- as a new one.

local fio = require('fio')
local log = require('log')
local fiber = require('fiber')
local errno = require('errno')
local net_box = require('net.box')
local ffi = require('ffi')
local utils = require('internal.utils')

-- _exit() skips the shutdown, which would write a new xlog with the
-- dropped rows. open(), fio_fsync() and close() make the renames durable
-- without a yield: fio goes through coio, and while it waits vinyl or
-- the WAL could create a file after the choice.
ffi.cdef([[
    void _exit(int status);
    int open(const char *path, int flags, ...);
    int fio_fsync(int fd);
    int close(int fd);
]])

local FETCH_TIMEOUT = 1
local CHECKPOINT_TIMEOUT = 3

local TRUNCATE_JOURNAL_CFG = {
    election_mode = 'off',
    replication = {},
    read_only = true,
    checkpoint_interval = 0,
    checkpoint_count = 2^31 - 1
}

local DATA_EXTS = {
    [''] = true,
    ['.snap'] = true,
    ['.memcs'] = true,
    ['.sortdata'] = true,
    ['.xlog'] = true,
    ['.vylog'] = true,
    ['.qvmeta'] = true,
}

local function vclock_map(vclock)
    if vclock == nil then return nil end
    local result = {}
    for id, lsn in pairs(vclock) do
        if lsn ~= nil then
            id, lsn = tonumber(id), tonumber(lsn)
            if id == nil or lsn == nil then
                box.error(box.error.ILLEGAL_PARAMS, 'invalid vclock')
            end
            result[id] = lsn
        end
    end
    return result
end

local function vclock_le(a, b)
    for id, lsn in pairs(a) do
        if id ~= 0 and lsn > (b[id] or 0) then
            return false
        end
    end
    return true
end

local function files_to_move(dirs, vclock, gc_vclock)
    local snap
    for _, c in ipairs(box.info.gc().checkpoints) do
        if vclock and vclock_le(c.vclock, vclock) and
           vclock_le(gc_vclock or {}, c.vclock) then
            snap = c.signature
        end
    end
    local rebootstrap = snap == nil or vclock_le(box.info.vclock, vclock)
    local all, cut = {}, {}
    for dir in pairs(dirs) do
        local pattern = fio.pathjoin((dir:gsub('[[*?]', '[%0]')), '*')
        for _, path in ipairs(fio.glob(pattern)) do
            local name = fio.basename(path)
            local sig, ext = name:gsub('%.inprogress$', ''):match('^(%d+)(.*)$')
            if sig and DATA_EXTS[ext] then
                local file = {dir = dir, path = path, name = name}
                table.insert(all, file)
                rebootstrap = rebootstrap or ext == '.vylog' or ext == '.qvmeta'
                if snap and ext ~= '' and ext ~= '.memcs' and
                   tonumber(sig) >= snap + (ext == '.xlog' and 0 or 1) then
                    table.insert(cut, file)
                end
            end
        end
    end
    local result = rebootstrap and all or cut
    table.sort(result, function(a, b) return a.name > b.name end)
    return result, rebootstrap
end

local function fetch_vclock_by_uuid(uuid)
    local replica = box.space._cluster.index.uuid:get(uuid)
    local info = replica ~= nil and box.info.replication[replica.id]
    if not info or not info.upstream then
        return nil, nil
    end
    local peer = info.upstream.peer
    local ok, conn = pcall(net_box.connect, (peer:gsub('^[^@]*@', '')),
                           {connect_timeout = FETCH_TIMEOUT,
                            fetch_schema = false})
    if not ok then
        return nil, nil
    end
    local ch = fiber.channel(1)
    local watcher = conn:watch('internal.ballot', function(_, value)
        ch:put(value, 0)
    end)
    local ballot = ch:get(FETCH_TIMEOUT)
    watcher:unregister()
    conn:close()
    ballot = type(ballot) == 'table' and ballot[box.iproto.key.BALLOT]
    if not ballot then
        return nil, nil
    end
    local key = box.iproto.ballot_key
    return ballot[key.VCLOCK], ballot[key.GC_VCLOCK]
end

local function truncate_journal(opts)
    if type(box.cfg) == 'function' then
        box.error(box.error.UNCONFIGURED)
    end
    utils.check_param_table(opts, {vclock = 'table', leader_uuid = 'string'}, 2)
    opts = opts or {}

    local leader_uuid = opts.leader_uuid
    local vclock, gc_vclock = opts.vclock, nil

    if vclock ~= nil and leader_uuid ~= nil then
        box.error(box.error.ILLEGAL_PARAMS, "only one of vclock or " ..
                                            "leader_uuid must be provided")
    end

    if leader_uuid ~= nil then
        vclock, gc_vclock = fetch_vclock_by_uuid(leader_uuid)
        if vclock == nil then
            log.warn("truncate_journal: can't read the ballot of %s, " ..
                     "continuing with rebootstrap", leader_uuid)
        end
    end
    vclock, gc_vclock = vclock_map(vclock), vclock_map(gc_vclock)

    local dirs = {}
    for _, opt in ipairs({'wal_dir', 'memtx_dir', 'vinyl_dir', 'quiver_dir'}) do
        if box.cfg[opt] ~= nil then
            dirs[fio.abspath(box.cfg[opt])] = true
        end
    end
    local backup = os.date('.split-brain-backup-%Y%m%dT%H%M%S')
    local function remove_backups()
        for dir in pairs(dirs) do
            os.remove(fio.pathjoin(dir, backup))
        end
    end
    for dir in pairs(dirs) do
        local ok, err = fio.mktree(fio.pathjoin(dir, backup))
        if not ok then
            remove_backups()
            box.error(box.error.SYSTEM, err)
        end
    end

    local saved_cfg = {}
    for option, _ in pairs(TRUNCATE_JOURNAL_CFG) do
        saved_cfg[option] = box.cfg[option]
    end

    local files, rebootstrap
    local ok, err = pcall(function()
        box.cfg(TRUNCATE_JOURNAL_CFG)
        box.ctl.wal_sync()

        local deadline = fiber.clock() + CHECKPOINT_TIMEOUT
        while box.info.gc().checkpoint_is_in_progress and
              fiber.clock() < deadline do
            fiber.sleep(0.01)
            box.ctl.wal_sync()
        end
        if box.info.gc().checkpoint_is_in_progress then
            error('failed to complete checkpoint within the timeout')
        end

        files, rebootstrap = files_to_move(dirs, vclock, gc_vclock)
    end)
    if not ok then
        pcall(box.cfg, saved_cfg)
        remove_backups()
        error(err, 0)
    end

    for _, file in ipairs(files) do
        local new_path = fio.pathjoin(file.dir, backup, file.name)
        local ok, err, code = os.rename(file.path, new_path)
        if not ok and code ~= errno.ENOENT then
            log.error('truncate_journal: failed to move %s: %s', file.name,
                      err)
            ffi.C._exit(1)
        end
    end
    for dir in pairs(dirs) do
        local fd = ffi.C.open(dir, 0)
        if fd < 0 or ffi.C.fio_fsync(fd) ~= 0 then
            log.warn('truncate_journal: failed to fsync %s: %s', dir,
                     errno.strerror())
        end
        if fd >= 0 then
            ffi.C.close(fd)
        end
    end
    log.warn('split-brain with %s: %s to %s, exiting to drop the rest',
             leader_uuid or 'the leader',
             rebootstrap and 'moved all the data' or 'moved the newer files',
             backup)
    ffi.C._exit(1)
end

box.ctl.truncate_journal = truncate_journal
