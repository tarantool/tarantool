## feature/core

* Added experimental `VECTOR` indexes on empty memtx spaces. Use
  `type = 'experimental.vector'` in `space:create_index()` to create one.
  A `VECTOR` index is a non-unique secondary index on one `embedding`
  field. Writes and rollbacks update the index. Use `index:alter()`
  to change its definition on an empty space.
