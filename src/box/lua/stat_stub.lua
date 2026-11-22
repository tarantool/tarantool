-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `box.stat` submodule provides access to request and network statistics.
---
---**Example:**
---
---```tarantoolsession
---tarantool> box.stat().DELETE
------
---- total: 0
---  rps: 0
---...
---```
---
---@class box.stat.request
---@field total number The total number of requests since startup.
---@field rps number The average number of requests per second.

---@class box.stat.net
---@field thread box.stat.net.thread Network statistics per thread.
---@operator call(any): table

---@class box.stat.net.thread
---@operator call(any): table

---@class box.stat.memtx
---@field tx fun(): table Statistics of the memtx transactional manager.
---@operator call(any): table

---@class box.stat.vinyl
---@operator call(any): table

---@class box.stat
---@field net box.stat.net Network activity.
---@field memtx box.stat.memtx Memtx storage engine activity.
---@field vinyl box.stat.vinyl Vinyl storage engine activity.
---@field reset fun() Reset request, network and storage engine statistics.
---@operator call(any): table

return nil
