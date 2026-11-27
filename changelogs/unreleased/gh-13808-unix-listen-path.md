## bugfix/core

* Fixed a bug where `box.cfg.listen` accepted oversized Unix socket paths
  and listened on a truncated path. Tarantool now reports
  `Unix socket path is too long` (gh-13808).
