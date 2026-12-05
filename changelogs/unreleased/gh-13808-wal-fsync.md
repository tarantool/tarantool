## bugfix/core

* On macOS, `wal_mode = 'fsync'` now requests a flush of the storage device
  write cache for the active WAL before acknowledging transactions. On a
  filesystem that does not support this operation, Tarantool rejects writes
  to a new WAL and refuses to start if it cannot reopen an existing WAL. If
  a flush fails after writing a batch, the instance stops without acknowledging
  it. Recovery may replay transactions from that batch (gh-13808).
