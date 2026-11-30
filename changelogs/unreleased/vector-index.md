## feature/core

* Added experimental `VECTOR` indexes for approximate nearest-neighbor search
  in memtx. A `VECTOR` index is a non-unique secondary index on one
  `embedding` field. Create the index on an empty space and set its dimension
  at creation. To change the index definition, drop and recreate the index.
* Lua `index:select()` and IPROTO `SELECT` support the `NEIGHBOR` iterator
  with an explicit limit from 0 to 1024.
