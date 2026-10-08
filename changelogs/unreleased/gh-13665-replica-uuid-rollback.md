## bugfix/replication

* Fixed a bug where a named replica disappeared from `box.info.replication`
  after rolling back a UUID change in `_cluster`. In debug builds, the
  rollback could cause an assertion failure instead (gh-13665).
