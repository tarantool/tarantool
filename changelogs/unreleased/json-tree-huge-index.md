## bugfix/core

* Fixed a signed integer overflow in `json_tree_add()` when a JSON path
  contained an index close to `INT_MAX`: doubling the children capacity
  overflowed `int` before the allocation could fail. Such indexes are
  now reported as out of memory.
