## feature/core

* Now the `O_DSYNC` flag is used instead of `O_SYNC` for WAL files with the
  `wal_mode = 'fsync'` configuration when the platform supports it. This makes
  WAL writes in the `fsync` mode slightly faster. Note that WAL files may have
  outdated access and modification times in their metadata (gh-10784).
