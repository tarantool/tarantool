## bugfix/box

* Fixed a bug when the `sysview` and `service` engines accepted index types
  other than TREE. Creating such an index on a system view space led to an
  assertion failure in debug builds (gh-14095).
