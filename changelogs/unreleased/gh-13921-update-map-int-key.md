## bugfix/box

* Fixed a crash in debug builds when an update request had an operation on a
  map by an integer key followed by an operation on the same map by a string
  key. Now such a request fails with the same error as when the operations
  go in the reverse order (gh-13921).
