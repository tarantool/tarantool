## feature/core

* Added experimental `VECTOR` indexes for approximate nearest-neighbor search
  in memtx. A `VECTOR` index is a non-unique secondary index on one
  `embedding` field. Its dimension is set at creation. Building it on a
  populated space requires a `TREE` primary index. To change the index
  definition, drop and recreate the index.
* Lua `index:select()` and IPROTO `SELECT` support the `NEIGHBOR` iterator
  with an explicit limit from 0 to 1024. The local Lua method `index:search()`
  supports filters and can return the distance to each match. A read view
  searches the index as it was when the view opened.
* Graph storage and rebuilds count toward the memtx memory quota. The index
  can reuse graph slots after the corresponding tuple versions are collected.
  `index:stat()` reports memory and slot usage, search work, and rebuilds.
