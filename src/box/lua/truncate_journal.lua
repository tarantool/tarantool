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
local xlog = require('xlog')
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
-- Same as gc_init() uses to keep all the checkpoints.
local KEEP_ALL_CHECKPOINTS = 2^31 - 1

-- Engine files and vinyl space directories, .inprogress included.
local DATA_EXTS = {
    [''] = true,
    ['.snap'] = true,
    ['.sortdata'] = true,
    ['.xlog'] = true,
    ['.vylog'] = true,
    ['.qvmeta'] = true,
}

-- A plain Lua table with gaps in replica ids passed through net.box may
-- come as an array with nulls. Turn it back into a map of numbers.
local function vclock_map(vclock)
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

-- The local component 0 is ignored.
local function vclock_le(a, b)
    for id, lsn in pairs(a) do
        if id ~= 0 and lsn > (b[id] or 0) then
            return false
        end
    end
    return true
end

-- The data files of the directory. Their names start with a zero-padded
-- signature, so the strings compare as numbers. fio.glob() doesn't yield,
-- unlike fio.listdir().
local function list_files(dir, files)
    -- Glob metacharacters in brackets match only themselves.
    local pattern = fio.pathjoin((dir:gsub('[[*?]', '[%0]')), '*')
    for _, path in ipairs(fio.glob(pattern)) do
        local name = fio.basename(path)
        local signature, ext = name:match('^(%d+)(.*)$')
        if signature ~= nil then
            ext = ext:gsub('%.inprogress$', '')
            if DATA_EXTS[ext] then
                table.insert(files, {dir = dir, path = path, name = name,
                                     signature = signature, ext = ext})
            end
        end
    end
end

-- The newest complete file with the extension that has nothing beyond
-- the vclock.
local function find_file(files, ext, vclock)
    local found, found_vclock
    for _, file in ipairs(files) do
        if file.name == file.signature .. ext and
           (found == nil or file.name > found.name) then
            local ok, meta = pcall(xlog.meta, file.path)
            if ok and vclock_le(meta.vclock, vclock) then
                found, found_vclock = file, meta.vclock
            end
        end
    end
    return found, found_vclock
end

-- Returns the leader's vclock and the vclock of its oldest row. The
-- ballot needs no credentials, so the user is cut off the address. Only
-- IPROTO_WATCH of the ballot is allowed without them, so no schema fetch
-- and no watch_once().
local function fetch_ballot(peer)
    local conn = net_box.connect((peer:gsub('^[^@]*@', '')),
                                 {connect_timeout = FETCH_TIMEOUT,
                                  fetch_schema = false})
    local ch = fiber.channel(1)
    local watcher = conn:watch('internal.ballot', function(_, value)
        ch:put(value, 0)
    end)
    local ballot = ch:get(FETCH_TIMEOUT)
    watcher:unregister()
    conn:close()
    ballot = type(ballot) == 'table' and ballot[box.iproto.key.BALLOT]
    if ballot then
        local key = box.iproto.ballot_key
        return vclock_map(ballot[key.VCLOCK]),
               vclock_map(ballot[key.GC_VCLOCK] or {})
    end
end

-- The snapshots newer than the vclock, the xlog that may hold the first
-- transaction to drop and all the later xlogs. Or all the data files if
-- the rest can't be recovered.
local function files_to_move(dirs, vclock, gc_vclock)
    local files = {}
    for dir in pairs(dirs) do
        list_files(dir, files)
    end
    local snap, snap_vclock = find_file(files, '.snap', vclock)
    local wal, wal_vclock = find_file(files, '.xlog', vclock)
    -- The instance recovers up to the snapshot or the start of that xlog.
    -- The leader must still have the rows after that point.
    local recovered = snap_vclock
    if wal ~= nil and snap ~= nil and vclock_le(snap_vclock, wal_vclock) then
        recovered = wal_vclock
    end
    local rebootstrap = snap == nil or
        -- The leader has turned the transactions into NOPs, so they have
        -- the same LSNs and nothing would be dropped.
        vclock_le(box.info.vclock, vclock) or
        (gc_vclock ~= nil and not vclock_le(gc_vclock, recovered))
    -- These files stay even after all the vinyl or quiver spaces are
    -- dropped.
    for _, file in ipairs(files) do
        if file.ext == '.vylog' or file.ext == '.qvmeta' then
            rebootstrap = true
        end
    end
    local result = {}
    for _, file in ipairs(files) do
        if rebootstrap or
           ((file.ext == '.snap' or file.ext == '.sortdata') and
            file.signature > snap.signature) or
           (file.ext == '.xlog' and (wal == nil or
                                     file.signature >= wal.signature)) then
            table.insert(result, file)
        end
    end
    -- Newest first, so in the cut case a move that stops halfway leaves
    -- a chain without gaps.
    table.sort(result, function(a, b) return a.name > b.name end)
    return result, rebootstrap
end

local function fsync_dir(dir)
    local fd = ffi.C.open(dir, 0)
    if fd < 0 or ffi.C.fio_fsync(fd) ~= 0 then
        log.warn('truncate_journal: failed to sync %s: %s', dir,
                 errno.strerror())
    end
    if fd >= 0 then
        ffi.C.close(fd)
    end
end

local function truncate_journal(leader_uuid, opts)
    if type(box.cfg) == 'function' then
        box.error(box.error.UNCONFIGURED)
    end
    utils.check_param(leader_uuid, 'leader_uuid', 'string', 2)
    utils.check_param_table(opts, {vclock = 'table'}, 2)
    opts = opts or {}
    if not box.info.ro then
        box.error(box.error.UNSUPPORTED, 'Writable instance',
                  'box.ctl.truncate_journal()')
    end
    local message, address = '', nil
    for _, peer in pairs(box.info.replication) do
        if peer.uuid == leader_uuid and peer.upstream ~= nil and
           peer.upstream.status == 'stopped' then
            message = tostring(peer.upstream.message)
            address = peer.upstream.peer
        end
    end
    if not message:startswith('Split-Brain discovered') then
        box.error(box.error.ILLEGAL_PARAMS,
                  'there is no split-brain with ' .. leader_uuid)
    end
    -- With opts.vclock the ballot is still needed for the oldest row.
    local vclock, gc_vclock = fetch_ballot(address)
    if vclock == nil then
        -- The address has no ssl_* parameters, so it fails with SSL that
        -- needs client certificates.
        log.warn("truncate_journal: can't read the ballot of %s, the " ..
                 "leader's oldest row isn't checked", address)
    end
    if opts.vclock ~= nil then
        vclock = vclock_map(opts.vclock)
    elseif vclock == nil then
        box.error(box.error.ILLEGAL_PARAMS,
                  "can't get the vclock of " .. leader_uuid)
    end
    local dirs = {}
    for _, option in ipairs({'wal_dir', 'memtx_dir', 'vinyl_dir',
                             'quiver_dir'}) do
        if box.cfg[option] ~= nil then
            dirs[fio.abspath(box.cfg[option])] = true
        end
    end
    local backup = os.date('.split-brain-backup-%Y%m%dT%H%M%S')
    -- Removes only the empty backup directories.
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
    -- The checkpoint count keeps gc from deleting the files that stay.
    -- Without elections only read_only keeps the instance from taking
    -- writes that are about to be dropped.
    local cfg = {election_mode = 'off', replication = {}, read_only = true,
                 checkpoint_interval = 0,
                 checkpoint_count = KEEP_ALL_CHECKPOINTS}
    local saved = {}
    for option in pairs(cfg) do
        saved[option] = box.cfg[option]
    end
    -- A running checkpoint renames its files in another thread. From the
    -- check below to the exit nothing yields. Still, a local write sent
    -- during the last wal_sync() may open a new xlog after the choice,
    -- and recovery then stops at the gap until the file is moved by
    -- hand.
    local ok, files, rebootstrap = pcall(function()
        box.cfg(cfg)
        box.ctl.wal_sync()
        while box.info.gc().checkpoint_is_in_progress do
            fiber.sleep(0.01)
            box.ctl.wal_sync()
        end
        return files_to_move(dirs, vclock, gc_vclock)
    end)
    if not ok then
        pcall(box.cfg, saved)
        remove_backups()
        error(files, 0)
    end
    for _, file in ipairs(files) do
        local ok, err, code = os.rename(file.path, fio.pathjoin(file.dir,
                                                                backup,
                                                                file.name))
        if not ok and code ~= errno.ENOENT then
            log.error('truncate_journal: failed to move %s: %s', file.name,
                      err)
            ffi.C._exit(1)
        end
    end
    for dir in pairs(dirs) do
        -- Removes the backup directory only if it's empty.
        if not os.remove(fio.pathjoin(dir, backup)) then
            fsync_dir(fio.pathjoin(dir, backup))
        end
        fsync_dir(dir)
    end
    log.warn('split-brain with %s: %s to %s, exiting to drop the rest',
             leader_uuid, rebootstrap and 'moved all the data' or
             'moved the newer files', backup)
    -- A normal exit would write a new xlog with the transactions to drop.
    -- The caller gets no response.
    ffi.C._exit(1)
end

box.ctl.truncate_journal = truncate_journal
