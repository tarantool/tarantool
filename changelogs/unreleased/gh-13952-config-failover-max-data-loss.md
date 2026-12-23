## feature/config

* Added the `failover.replicasets.<replicaset_name>.max_data_loss` option
  for replica sets with synchronous replication. It lets the failover
  coordinator keep the replica set writable at the cost of losing confirmed
  transactions. The value is the maximum number of journal rows that
  the coordinator drops from an instance to let it follow the new master.
  By default, no confirmed transactions can be lost. The option works in
  Tarantool Enterprise Edition (gh-13952).
