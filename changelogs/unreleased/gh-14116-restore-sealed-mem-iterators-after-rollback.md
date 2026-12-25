## bugfix/vinyl

* Fixed a bug when a Vinyl iterator returned a rolled-back tuple after
  yielding on a disk read, allowing a read-write transaction to commit despite
  reading the rolled-back data (gh-14116).
