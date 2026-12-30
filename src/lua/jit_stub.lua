---@meta
-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `jit` module has functions for tracing the
---[LuaJIT](http://luajit.org) Just-In-Time compiler's progress, showing the
---byte-code or assembler output that the compiler produces, and in general
---providing information about what LuaJIT does with Lua code.
---
---The `jit` module includes the following submodules:
---
---**Bytecode listing**
---
---The [jit.bc](../class/jit.bc.html) submodule lists the bytecode of a
---Lua function.
---
---**Compiler dump**
---
---The [jit.dump](../class/jit.dump.html) submodule prints the intermediate
---or machine code of the following Lua code.
---
---**Verbose mode**
---
---The [jit.v](../class/jit.v.html) submodule prints a trace of LuaJIT's
---progress compiling and interpreting code.
---
---**Optimization control**
---
---The [jit.opt](../class/jit.opt.html) namespace provides JIT compiler
---optimization control.
---
---**Disassembly**
---
---The [jit.dis_x86](../class/jit.dis_x86.html) submodule prints the i386
---assembler code of a string of bytes.
---
---The [jit.dis_x64](../class/jit.dis_x64.html) submodule prints the x86-64
---assembler code of a string of bytes.
---
---**Example:**
---
---```lua
---jit.off(true, true)
---```
---
---@class jit
local jit = {}

---Turn on the JIT compiler for the whole VM, a function, or all functions.
---
---With no arguments, turns the JIT compiler on for the whole VM. A function
---argument enables JIT compilation for that function. Passing `true` selects
---the current function. When `recursive` is `true`, the setting is also
---applied to all sub-functions.
---
---@param func? function|boolean a function to enable JIT compilation for,
---    or `true` for the current function.
---@param recursive? boolean when `true`, apply the setting to all
---    sub-functions.
---@return nil
function jit.on(func, recursive) end

---Turn off the JIT compiler for the whole VM, a function, or all functions.
---
---With no arguments, turns the JIT compiler off for the whole VM. A function
---argument disables JIT compilation for that function and flushes already
---compiled code from the cache. Passing `true` selects the current function.
---When `recursive` is `true`, the setting is also applied to all
---sub-functions.
---
---@param func? function|boolean a function to disable JIT compilation for,
---    or `true` for the current function.
---@param recursive? boolean when `true`, apply the setting to all
---    sub-functions.
---@return nil
function jit.off(func, recursive) end

---Flush compiled code from the cache.
---
---With no arguments, flushes the whole cache. A function argument flushes
---the code for that function without changing its JIT enable/disable status.
---Passing `true` selects the current function. A number argument flushes the
---root trace with that number and all of its side traces. When `recursive` is
---`true`, the setting is also applied to all sub-functions.
---
---@param func? function|boolean|integer a function or trace number to flush,
---    or `true` for the current function.
---@param recursive? boolean when `true`, apply the setting to all
---    sub-functions.
---@return nil
function jit.flush(func, recursive) end

---Return the current status of the JIT compiler.
---
---The first result is `true` if the JIT compiler is turned on and `false`
---otherwise. The remaining results are strings for CPU-specific features and
---enabled optimizations.
---
---@return boolean status whether the JIT compiler is enabled.
---@return string ... CPU-specific features and enabled optimizations.
function jit.status() end

---Attach or detach a LuaJIT virtual machine event callback.
---
---When `event` is omitted, detaches the callback from all events.
---
---@param func function the callback function to attach or detach.
---@param event? string the event name; when omitted, detach the callback
---    from all events.
---@return nil
function jit.attach(func, event) end

---The LuaJIT version string.
---@type string
jit.version = ''

---The version number of the LuaJIT core. Version `xx.yy.zz` is represented
---by the decimal number `xxyyzz`.
---@type integer
jit.version_num = 0

---The target OS name: `'Windows'`, `'Linux'`, `'OSX'`, `'BSD'`, `'POSIX'`,
---or `'Other'`.
---@type 'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'
jit.os = 'Linux'

---The target architecture name: `'x86'`, `'x64'`, `'arm'`, `'arm64'`,
---`'ppc'`, `'mips'`, or `'mips64'`.
---@type string
jit.arch = ''

---@class jit.opt
local jit_opt = {}

---Set JIT compiler optimization flags.
---
---The arguments can be:
---
---* Optimization levels `0`, `1`, `2`, or `3` as a string or an integer:
---  `0` turns off all optimizations; `1` enables `fold`, `cse`, and `dce`;
---  `2` enables level `1` plus `narrow` and `loop`; `3` enables level `2`
---  plus `fwd`, `dse`, `abc`, `sink`, and `fuse` (the default).
---* Optimization flags: `flag`, `+flag`, or `-flag` to enable or disable an
---  individual optimization.
---* Parameters in the form `name=value`.
---
---Arguments are applied from left to right; setting an optimization level
---replaces all optimization flags set earlier. With no arguments, the
---default optimization level `3` is restored.
---
---Available optimization flags:
---
---* `fold` -- constant folding, simplifications, and reassociation.
---* `cse` -- common-subexpression elimination.
---* `dce` -- dead-code elimination.
---* `narrow` -- narrowing of numbers to integers.
---* `loop` -- loop optimizations (code hoisting).
---* `fwd` -- load forwarding (L2L) and store forwarding (S2L).
---* `dse` -- dead-store elimination.
---* `abc` -- array bounds check elimination.
---* `sink` -- allocation/store sinking.
---* `fuse` -- fusion of operands into instructions.
---* `fma` -- fused multiply-add. It is not enabled by default because it
---  affects floating-point result accuracy.
---
---Available parameters and their defaults:
---
---* `maxtrace=1000` -- maximum number of traces in the cache.
---* `maxrecord=4000` -- maximum number of recorded IR instructions.
---* `maxirconst=500` -- maximum number of IR constants of a trace.
---* `maxside=100` -- maximum number of side traces of a root trace.
---* `maxsnap=500` -- maximum number of snapshots for a trace.
---* `minstitch=0` -- minimum number of IR instructions for a stitched
---  trace.
---* `hotloop=56` -- number of iterations to detect a hot loop or hot call.
---* `hotexit=10` -- number of taken exits to start a side trace.
---* `tryside=4` -- number of attempts to compile a side trace.
---* `instunroll=4` -- maximum unroll factor for instable loops.
---* `loopunroll=15` -- maximum unroll factor for loop ops in side traces.
---* `callunroll=3` -- maximum unroll factor for pseudo-recursive calls.
---* `recunroll=2` -- minimum unroll factor for true recursion.
---* `sizemcode` -- size of each machine code area in KB. The default is
---  `64` on 64-bit platforms and Windows, and `32` on other platforms.
---* `maxmcode=512` -- maximum total size of all machine code areas in KB.
---
---**Example:**
---
---```lua
---jit.opt.start(2)
---jit.opt.start('-dce')
---jit.opt.start('hotloop=10', 'hotexit=2')
---```
---
---@param ... string|integer optimization levels (`0`-`3`), optimization
---    flags (`flag`, `+flag`, `-flag`), or `name=value` parameters.
---@return nil
function jit_opt.start(...) end

---JIT compiler optimization control.
---@type jit.opt
jit.opt = jit_opt

return jit
