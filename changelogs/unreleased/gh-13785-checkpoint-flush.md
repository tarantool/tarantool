## bugfix/replication

* Fixed a crash that could occur when synchronous transactions completed
  after a checkpoint build failed: e.g. during snapshot, replica bootstrap,
  or backup (gh-13785).
