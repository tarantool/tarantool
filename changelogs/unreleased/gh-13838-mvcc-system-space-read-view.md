## bugfix/memtx

* Fixed inconsistent reads of system spaces from memtx MVCC read views, which
  could cause a crash when creating an SQL constraint (gh-13838).
