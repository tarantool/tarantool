## bugfix/luajit

Backported patches from the vanilla LuaJIT trunk (gh-13442). The following
issues were fixed as part of this activity:

* Fixed a sanitizer warning in FFI pointer arithmetic via a metamethod.
* Fixed buffer shrinking during `__tostring` metamethod invocation in
  `string.format()` (gh-4171).
* Fixed the argument check in `math.floor()` and `math.ceil()`.
* Fixed recording of `bit.tobit()`.
* Fixed recording of `IR_CONV` with `-O-dce`.
* Fixed the external C call stack check when using `LUAJIT_MODE_WRAPCFUNC`.
* Fixed `BC_JFORI` on an empty FP range on arm64.
* Fixed `J->maxslot` after `ffi.offsetof()` recording.
* Fixed fusion of sign extensions into logical operands on arm64.
* Fixed `getmetatable()` for the cleared `__metatable` field on arm64.
