## feature/core

* Added experimental `VECTOR` indexes for approximate nearest-neighbor search
  in memtx. Use `type = 'experimental.vector'` in `space:create_index()`
  to create one. A `VECTOR` index is a non-unique secondary index on one
  `embedding` field. Building it on a populated space requires a `TREE`
  primary index. Changing the dimension, distance metric, `m`, or
  `ef_construction` with `index:alter()` rebuilds the graph. Changing
  `ef_search` takes effect on the next search.
* Lua `index:select()` and IPROTO `SELECT` support the `NEIGHBOR` iterator
  with an explicit limit from 0 to 1024. The local Lua method `index:search()`
  supports filters and can return the distance to each match. A read view
  searches the index as it was when the view opened.
* Graph storage and rebuilds count toward the memtx memory quota. The index
  can reuse graph slots after the corresponding tuple versions are collected.
  Use `index:compact()` to request a background graph rebuild.
  `index:stat()` reports memory and slot usage, search work, and rebuilds.
