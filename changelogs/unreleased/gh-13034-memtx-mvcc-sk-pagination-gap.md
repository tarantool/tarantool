## bugfix/memtx

* Fixed a bug where a transaction using MVCC missed a conflict after
  reading a non-unique secondary index with pagination (gh-13034).
