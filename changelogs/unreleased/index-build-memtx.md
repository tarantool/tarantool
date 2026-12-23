## bugfix/memtx

* Build indexes in prepared batches with explicit rollback of copied tuples.
  Unique checks account for earlier changes in the same transaction, including
  savepoint rollback. Functional keys are retained until commit or rollback.
