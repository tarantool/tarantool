---@meta

---The `package` module is the standard Lua library for loading modules.
---Tarantool extends it with the `searchroot` and `setsearchroot` functions
---that define the root directory from which dependencies are loaded.

---@class package
---@field path string File paths used to search for Lua modules.
---@field cpath string File paths used to search for C modules.
---@field loaded table<string, any> Lua or C modules loaded by Tarantool.
---@field searchroot fun(): string? Return the current search root.
---@field setsearchroot fun(search_root?: string) Set the search root.

local package = {}

---Return the current search root, which defines the path to the root
---directory from which dependencies are loaded.
---
---By default, the search root is the current directory.
---
---@return string? root The search root path, or nil on error.
function package.searchroot() end

---Set the search root, which defines the path to the root directory from
---which dependencies are loaded.
---
---Without an argument, the search root is derived from the calling
---function's source file. Pass `box.NULL` to unset it.
---
---@param search_root? string A relative or absolute path to the search
---    root. A relative path is expanded to an absolute one.
function package.setsearchroot(search_root) end

---File paths used to search for Lua modules.
---@type string
package.path = ''

---File paths used to search for C modules.
---@type string
package.cpath = ''

---Lua or C modules loaded by Tarantool.
---@type table<string, any>
package.loaded = {}

return package
