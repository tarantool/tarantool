## bugfix/memtx

* Fixed a concurrent index build failing with `OutOfMemory` on a memory quota
  overrun during a rollback (gh-13989).
