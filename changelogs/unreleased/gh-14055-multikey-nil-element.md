## bugfix/core

* Fixed a crash on insertion of a tuple with a nil element into an array indexed
  by a multikey JSON path such as `data[*].name`. Such a tuple is now rejected
  if the indexed field is not nullable (gh-14055).
