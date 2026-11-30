## feature/core

* Added experimental `VECTOR` indexes on empty memtx spaces. A `VECTOR`
  index is a non-unique secondary index on one `embedding` field. Its
  dimension is set at creation. Writes and rollbacks update the index.
  To change the index definition, drop and recreate the index.
