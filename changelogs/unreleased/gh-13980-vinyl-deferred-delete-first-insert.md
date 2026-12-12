## bugfix/vinyl

* Fixed an assertion failure on dump of a space with deferred DELETEs after
  UPSERT, DELETE and UPSERT of a missing key in one transaction (gh-13980).
