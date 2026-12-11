## bugfix/replication

* Fixed a bug when removal of a replica from `replication.peers` or instance
  shutdown could hang until the next row or heartbeat from that replica, which
  is up to `replication.timeout` when the replica has nothing to send
  (gh-14005).
