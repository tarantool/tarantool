## bugfix/replication

* Fixed a leader confirming synchronous transactions after a replica, which
  had voted for a new leader in a newer term, reconnected to it (gh-13668).

----
This makes the new instances ignore synchronous replication acks from instances
older than 2.11. Users must upgrade to 3.x via the latest 2.x.
