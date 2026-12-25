## bugfix/sql

* Fixed a bug where anonymous bind variables (`?`) were numbered not in
  the order they appear in the query, e.g. in `SELECT ? LIKE ?` or in
  `SELECT ? FROM t LIMIT ?` the values were bound to the wrong variables
  (gh-5485).
