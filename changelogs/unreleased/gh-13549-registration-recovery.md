## bugfix/replication

* Replicas started with `replication_anon = false` now register if they have no
  recovered instance ID, even if no upstream has registered them yet. This fixes
  startup failures after interrupted registration of an anonymous replica and
  allows replicas removed from the replicaset to register again on restart
  (gh-13549).
