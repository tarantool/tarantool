## bugfix/core

* Fixed non-repeatable reads in `best-effort` transactions after a rollback to
  a savepoint or a failed statement. Prepared tuples already visible to the
  transaction now remain visible when all its writes are rolled back
  (gh-13854).
