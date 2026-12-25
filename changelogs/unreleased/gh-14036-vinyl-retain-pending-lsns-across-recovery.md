## bugfix/vinyl

* Fixed confirmation of recovered synchronous transactions when WAL contains
  later transactions still waiting for them. The committed LSN used for read
  views now stays below the first unresolved Vinyl transaction (gh-14036).
