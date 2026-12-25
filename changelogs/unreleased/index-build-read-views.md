## bugfix/core

* Abort active MVCC transactions before publishing a changed space schema,
  including transactions that have only read other spaces. Also reject later
  attempts to enter a snapshot older than the schema change. This prevents
  fractured reads and access to a new index through an incompatible snapshot
  (gh-13689).
