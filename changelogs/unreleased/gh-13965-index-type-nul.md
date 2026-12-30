## bugfix/box

* Fixed a bug when an index type with an embedded NUL byte (e.g.
  `'tree\0suffix'`) was accepted as the type before the NUL byte while
  `_index` stored the whole string. Now such types are rejected with
  the `ER_INDEX_TYPE` error (gh-13965).
