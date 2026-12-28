## bugfix/memtx

* Fixed a crash when a `space:delete_range()` call matches no tuples to delete
  while a secondary index is being built in the background (gh-14205).
