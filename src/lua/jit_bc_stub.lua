---@meta
-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `jit.bc` submodule lists the bytecode of a Lua function.
---
---**Example:**
---
---```tarantoolsession
---tarantool> jit_bc = require('jit.bc')
--- ---
---...
---
---tarantool> function f()
---         > print("D")
---         > end
--- ---
---...
---
---tarantool> jit_bc.dump(f)
--- -- BYTECODE -- 0x01113163c8:1-3
--- 0001    GGET     0   0      ; "print"
--- 0002    KSTR     2   1      ; "D"
--- 0003    CALL     0   1   2
--- 0004    RET0     0   1
---
--- ---
---...
---```
---
---The output destination is controlled by the `out` argument of `dump()`
---or the `outfile` argument of `on()` and `start()`. Without `out`,
---`dump()` writes to stdout. Without `outfile`, `on()` uses the
---`LUAJIT_LISTFILE` environment variable or stderr. A `'-'` value selects
---stdout.
---
---@class jit.bc
local jit_bc = {} -- luacheck: ignore 241

---Return a single bytecode line.
---
---@param func function a Lua function or prototype.
---@param pc integer the program counter (bytecode instruction index).
---@param prefix? string optional prefix for the instruction line.
---@return string? line the formatted bytecode line, or `nil` if `pc` is out
---    of range.
function jit_bc.line(func, pc, prefix) end

---Print the byte code of a function.
---
---**Example:**
---
---```lua
---function f()
---    print("D")
---end
---require('jit.bc').dump(f)
---```
---
---The `out` argument selects the output object and `all` enables recursive
---dumping of sub-functions. Without `out`, output is written to stdout.
---
---@param func function a Lua function or prototype.
---@param out? table an output object with `write()` and `flush()` methods;
---    defaults to stdout.
---@param all? boolean when `true`, dump all sub-functions recursively.
---@return nil
function jit_bc.dump(func, out, all) end

---Collect branch targets of a function.
---
---@param func function a Lua function or prototype.
---@return table<integer, boolean> targets a set of branch target program
---    counters.
function jit_bc.targets(func) end

---Open the output file and attach a bytecode listing handler.
---
---Without `outfile`, the output is written to the file specified by the
---`LUAJIT_LISTFILE` environment variable or to stderr. A `'-'` value selects
---stdout.
---
---@param outfile? string an output file name; `'-'` selects stdout.
---@return nil
function jit_bc.on(outfile) end

---Detach the bytecode listing handler.
---
---@return nil
function jit_bc.off() end

---Alias for `jit.bc.on()`, used by the `-jbc` command-line option.
---
---@param outfile? string an output file name; `'-'` selects stdout.
---@return nil
function jit_bc.start(outfile) end
