## bugfix/memtx

* Fixed a bug in the `BITSET` index, because of which the `EQ` iterator
  returned keys that were not equal to the requested one for the `string` and
  `varbinary` fields: longer keys with the same prefix and keys that differ
  only by trailing zero bytes (gh-14112).
