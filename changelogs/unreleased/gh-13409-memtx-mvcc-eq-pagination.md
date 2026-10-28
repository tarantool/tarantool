## bugfix/memtx

* Fixed a crash and a missed conflict when an `EQ` or `REQ` select
  resumed from an `after` position with MVCC enabled (gh-13409).
