## bugfix/core

* On macOS, `wal_mode = 'fsync'` now requests a flush of the storage device
  write cache for the active WAL file before acknowledging transactions
  (gh-13808).
