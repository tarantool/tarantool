## bugfix/replication

* Fixed a bug where an applier stopped on a lagging replica when a deleted
  replica's numeric ID was reused for another UUID (gh-13860).
