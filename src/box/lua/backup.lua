-- backup.lua (internal file)

---The `box.backup` submodule contains functions that are helpful for backup
---in certain situations: `start()`, `stop()`, `info()`, and the
---`recovery_point` submodule.

---@class box.backup
---@field start fun(n?: integer): string[] Start a backup.
---Informs the server that activities related to the removal of outdated
---backups must be suspended.
---
---To guarantee an opportunity to copy these files, Tarantool will not delete
---them. But there will be no read-only mode and checkpoints will continue by
---schedule as usual.
---
---The `n` argument indicates the checkpoint to use relative to the latest
---checkpoint. `n = 0` means the latest checkpoint, `n = 1` means the first
---checkpoint before the latest one, and so on. The default is zero.
---
---**Example:**
---
---```tarantoolsession
---tarantool> box.backup.start()
------
---- - - ./00000000000000000015.snap
---  - ./00000000000000000000.vylog
---  - ./513/0/00000000000000000002.index
---  - ./513/0/00000000000000000002.run
---...
---```
---@field stop fun() Stop a backup.
---Informs the server that normal operations may resume.
---@field info fun(): box.backup.info? Get backup information.
---@field recovery_point box.backup.recovery_point Backup recovery points.

---@class box.backup.info
---@field type 'incremental'|'full' The backup type.
---@field files string[] The names of snapshot and vinyl files that should
---    be copied.
---@field vclock table<integer, integer> The vclock of the backup: replica
---    id to lsn.
---@field prev_vclock? table<integer, integer> The previous vclock, present
---    for an incremental backup.
---@field expires_at? number The time when the backup expires.
---@field recovery_points box.backup.recovery_point_object[] The recovery
---    points the backup is based on.

---@class box.backup.recovery_point
---The `box.backup.recovery_point` submodule.
---@field create fun(options?: {label?: string}):
---    box.backup.recovery_point_object Create a recovery point.

---@class box.backup.recovery_point_object
---A recovery point, created by `box.backup.recovery_point.create()`.
---@field timestamp number The creation time as seconds since the epoch.
---@field replica_id integer The id of the replica that created the point.
---@field lsn integer The lsn of the recovery point.
---@field label? string The label of the recovery point.

local fiber = require('fiber')
local utils = require('internal.utils')

---@generic F
---@param f F
---@return F
local suid = function(f)
    return function(...)
        return box.session.su('admin', f, ...)
    end
end

---@generic F
---@param f F
---@return F
local api_trace = function(f)
    return function(...)
        return utils.call_at(1, f, ...)
    end
end

box.internal.recovery_point_yield_loops = 1000

-- The manager API (recovery_point.manager_*) is installed earlier.
assert(box.backup.recovery_point)

---Get information about the current backup.
---
---Returns a table with the backup files, the vclock, the backup type, and
---the recovery points the backup is based on, or nil if there is no active
---backup.
---
---@return box.backup.info? Info the backup information.
local box_backup_info = function()
    local info = box.internal.backup_info()
    if info == nil then
        return nil
    end
    local recovery_points = {}
    local begin_vclock
    assert(info.type == 'incremental' or
           info.type == 'full', 'unexpected backup type')
    if info.type == 'incremental' then
        begin_vclock = info.prev_vclock
    elseif info.type == 'full' then
        begin_vclock = info.checkpoint_vclock
    end
    local loops = 1
    for _, tuple in box.space._recovery_point:pairs() do
        local begin_lsn = begin_vclock[tuple.replica_id] or 0
        local end_lsn = info.vclock[tuple.replica_id] or 0
        if tuple.lsn > begin_lsn and
           tuple.lsn <= end_lsn then
            table.insert(recovery_points, {
                timestamp = tonumber(tuple.timestamp) / 1e9,
                replica_id = tuple.replica_id,
                lsn = tuple.lsn,
                label = tuple.opts.label,
            })
        end
        if loops % box.internal.recovery_point_yield_loops == 0 then
            fiber.yield()
        end
        loops = loops + 1
    end
    info.recovery_points = recovery_points
    -- Clear internal field used only to filter recovery points.
    info.checkpoint_vclock = nil
    return info
end

box.backup.info = suid(box_backup_info)
box.backup.info = api_trace(box.backup.info)

box.backup.recovery_point.create = suid(box.internal.recovery_point_create)
box.backup.recovery_point.create = api_trace(box.backup.recovery_point.create)
