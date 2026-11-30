## feature/core

* Added experimental `VECTOR` indexes for approximate nearest-neighbor search
  in memtx. Use `type = 'experimental.vector'` in `space:create_index()`
  to create one. A `VECTOR` index is a non-unique secondary index on one
  `embedding` field. Create the index on an empty space. Changing
  `ef_search` with `index:alter()` takes effect on the next search.
* Lua `index:select()` and IPROTO `SELECT` support the `NEIGHBOR` iterator
  with an explicit limit from 0 to 1024.
