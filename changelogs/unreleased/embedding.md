## feature/core

* Added the `embedding` field type for vectors of 1 to 4096 finite float32
  coordinates. The `experimental.embedding` Lua module provides `new()` to
  create an embedding from an array, `is()` to check its type, and `totable()`
  to read its coordinates. Tuples preserve the packed coordinates across
  recovery and IPROTO requests. Both `msgpack` and `msgpackffi` encode them
  as MessagePack extension 9 in little-endian order.
