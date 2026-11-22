-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `box.slab` submodule provides access to slab allocator statistics. The
---slab allocator is the main allocator used to store tuples. It can be used
---to monitor the total memory usage and memory fragmentation.
---
---`box.runtime.info()` from the same documentation page reports memory usage
---for the Lua runtime.

---@class box.slab.info
---@field items_size number Memory allocated only for tuples.
---@field items_used number Memory used only for tuples.
---@field items_used_ratio number The items_used / items_size ratio.
---@field quota_size number Memory limit for the slab allocator.
---@field quota_used number Memory used by the slab allocator.
---@field quota_used_ratio number The quota_used / quota_size ratio.
---@field arena_size number Memory allocated for tuples and indexes.
---@field arena_used number Memory used for tuples and indexes.
---@field arena_used_ratio number The arena_used / arena_size ratio.

---@class box.slab.stats
---@field mem_free number Allocated but currently unused memory.
---@field mem_used number Memory used for tuples and indexes.
---@field item_count number The number of stored items.
---@field item_size number The size of each data item.
---@field slab_count number The number of allocated slabs.
---@field slab_size number The size of each allocated slab.

---@class box.slab
---@field info fun(): box.slab.info Show an aggregated memory usage report.
---@field stats fun(): box.slab.stats[] Show a detailed memory usage report.

---@class box.runtime.info
---@field lua number The size of the Lua heap.
---@field maxalloc number The maximum size of the runtime memory.
---@field used number The number of bytes used by the runtime memory.

---@class box.runtime
---@field info fun(): box.runtime.info Show a memory usage report for the Lua
---    runtime.

return nil
