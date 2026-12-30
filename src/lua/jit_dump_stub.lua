---@meta
-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `jit.dump` submodule prints the intermediate or machine code of the
---following Lua code.
---
---**Example:**
---
---```tarantoolsession
---tarantool> jit_dump = require('jit.dump')
---tarantool> jit_dump.on('m')
---tarantool> -- run some Lua code to dump its machine code
---...
---tarantool> jit_dump.off()
--- ---
---...
---```
---
---The `option` and `output_file` arguments of `on()` and `start()` select
---dump features and the output destination. Without `output_file`, output
---is written to the `LUAJIT_DUMPFILE` environment variable or to stdout.
---Features are described in `jit.dump.on()`.
---
---@class jit.dump
local jit_dump = {} -- luacheck: ignore 241

---Print the intermediate or machine code of the following Lua code.
---
---The `option` string selects dump features. If it starts with `+`,
---features are added to the default set `t`, `b`, `i`, `m`; if it starts
---with `-`, features are removed from the default set; otherwise features
---replace the default set. Supported features are:
---
---* `t` -- print a line for each started, ended, or aborted trace.
---* `b` -- dump the traced bytecode.
---* `i` -- dump the IR.
---* `r` -- augment the IR with register and stack slots.
---* `s` -- dump the snapshot map.
---* `m` -- dump the generated machine code.
---* `x` -- print each taken trace exit.
---* `X` -- print each taken trace exit and register contents.
---* `a` -- print the IR of aborted traces too.
---
---The output format is set with `T` (plain text), `A` (ANSI-colored
---text), or `H` (colorized HTML). Without `output_file`, output is written
---to the file specified by `LUAJIT_DUMPFILE` or to stdout. A `'-'` value
---selects stdout.
---
---**Example:**
---
---```lua
---require('jit.dump').on('m')
---```
---
---@param option? string dump features to enable or disable.
---@param output_file? string an output file name; `'-'` selects stdout.
---@return nil
function jit_dump.on(option, output_file) end

---Disable printing the intermediate or machine code of the following Lua
---code.
---
---@return nil
function jit_dump.off() end

---Alias for `jit.dump.on()`, used by the `-jdump` command-line option.
---
---@param option? string dump features to enable or disable.
---@param output_file? string an output file name; `'-'` selects stdout.
---@return nil
function jit_dump.start(option, output_file) end
