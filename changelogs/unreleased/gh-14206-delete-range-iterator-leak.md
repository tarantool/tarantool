## bugfix/memtx

* Fixed a memory leak when a `space:delete_range()` call fails with an
  out-of-memory error (gh-14206).
