---@meta
-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `jit.v` submodule prints a trace of LuaJIT's progress compiling and
---interpreting code.
---
---**Example:**
---
---```tarantoolsession
---tarantool> jit_v = require('jit.v')
---tarantool> jit_v.on()
---tarantool> -- run some Lua code to print trace information
---...
---tarantool> jit_v.off()
--- ---
---...
---```
---
---The output destination is controlled by the `output_file` argument of
---`on()` and `start()`. Without it, output goes to the file specified by
---`LUAJIT_VERBOSEFILE` or to stderr. A `'-'` value selects stdout.
---
---@class jit.v
local jit_v = {} -- luacheck: ignore 241

---Print a trace of LuaJIT's progress compiling and interpreting code.
---
---Without `output_file`, the output is written to the file specified by the
---`LUAJIT_VERBOSEFILE` environment variable or to stderr. A `'-'` value
---selects stdout.
---
---**Example:**
---
---```lua
---require('jit.v').on()
---```
---
---@param output_file? string an output file name; `'-'` selects stdout.
---@return nil
function jit_v.on(output_file) end

---Disable printing a trace of LuaJIT's progress compiling and interpreting
---code.
---
---@return nil
function jit_v.off() end

---Alias for `jit.v.on()`, used by the `-jv` command-line option.
---
---@param output_file? string an output file name; `'-'` selects stdout.
---@return nil
function jit_v.start(output_file) end
