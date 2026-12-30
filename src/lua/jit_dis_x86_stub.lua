---@meta
-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `jit.dis_x86` submodule prints the i386 assembler code of a string of
---bytes.
---
---**Example:**
---
---```tarantoolsession
---tarantool> jit_dis_x86 = require('jit.dis_x86')
--- ---
---...
---
---tarantool> jit_dis_x86.disass('\x97')
---00000000  97                xchg eax, edi
--- ---
---...
---```
---
---The `disass()` and `disass64()` functions accept an optional starting
---address and an optional output callback. The `create()` and `create64()`
---functions return a context with a configurable `hexdump` width and a
---`disass()` method.
---
---@class jit.dis_x86
local jit_dis_x86 = {} -- luacheck: ignore 241

---Create an i386 disassembler context.
---
---@param code string a string of bytes to disassemble.
---@param addr? integer the address of the first byte; defaults to `0`.
---@param out? fun(s: string): nil a callback that receives disassembled
---    lines; defaults to `io.write`.
---@return jit.dis_x86.context context the disassembler context.
function jit_dis_x86.create(code, addr, out) end

---Create an x86-64 disassembler context.
---
---@param code string a string of bytes to disassemble.
---@param addr? integer the address of the first byte; defaults to `0`.
---@param out? fun(s: string): nil a callback that receives disassembled
---    lines; defaults to `io.write`.
---@return jit.dis_x86.context context the disassembler context.
function jit_dis_x86.create64(code, addr, out) end

---Print the i386 assembler code of a string of bytes.
---
---**Example:**
---
---```lua
---require('jit.dis_x86').disass('\x97')
---```
---
---The `code` argument is the byte string to disassemble. The optional
---`addr` sets the address of the first byte (default `0`), and the optional
---`out` callback receives disassembled lines (default `io.write`).
---
---@param code string a string of bytes to disassemble.
---@param addr? integer the address of the first byte; defaults to `0`.
---@param out? fun(s: string): nil a callback that receives disassembled
---    lines; defaults to `io.write`.
---@return nil
function jit_dis_x86.disass(code, addr, out) end

---Print the x86-64 assembler code of a string of bytes.
---
---@param code string a string of bytes to disassemble.
---@param addr? integer the address of the first byte; defaults to `0`.
---@param out? fun(s: string): nil a callback that receives disassembled
---    lines; defaults to `io.write`.
---@return nil
function jit_dis_x86.disass64(code, addr, out) end

---Return the i386 register name for a register ID.
---
---@param r integer the register identifier.
---@return string name the register name.
function jit_dis_x86.regname(r) end

---Return the x86-64 register name for a register ID.
---
---@param r integer the register identifier.
---@return string name the register name.
function jit_dis_x86.regname64(r) end

---@class jit.dis_x86.context
---@field code string The byte string to disassemble.
---@field addr integer The current address.
---@field out fun(s: string): nil The output callback.
---@field pos integer The current position in the input.
---@field start integer The start position.
---@field stop integer The stop position.
---@field hexdump integer The number of bytes per hexdump line.
---@field x64 boolean Whether the context disassembles x86-64 code.
local jit_dis_x86_context = {} -- luacheck: ignore 241

---Disassemble a range of the input.
---
---@param ofs? integer start offset in the input; defaults to `0`.
---@param len? integer number of bytes to disassemble.
---@return nil
function jit_dis_x86_context:disass(ofs, len) end
