## bugfix/vinyl

* Fixed an assertion failure when dumping a space with deferred DELETE
  operations after UPSERT, DELETE, and UPSERT of a missing key in one
  transaction (gh-13980).
