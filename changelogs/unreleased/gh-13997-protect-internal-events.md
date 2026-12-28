## bugfix/core

* Fixed a bug when `box.broadcast()` allowed an application to override
  built-in events in the `internal.` namespace, such as `internal.ballot`, and
  thus break replication connections. Now it raises an error for such keys, as
  it already does for `box.` keys (gh-13997).
