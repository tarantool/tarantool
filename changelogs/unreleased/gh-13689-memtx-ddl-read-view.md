## bugfix/core

* Fixed a memtx MVCC isolation bug that allowed a read-only transaction
  to observe only part of an atomic update after index creation (gh-13689).
