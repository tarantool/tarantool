## bugfix/replication

* Fixed a leader confirming synchronous transactions after a replica, which
  had voted for a new leader in a newer term, reconnected to it (gh-13668).

----
With this fix it is especially important to upgrade the replicas first and the
leader last in a rolling upgrade from a version older than 2.11.
