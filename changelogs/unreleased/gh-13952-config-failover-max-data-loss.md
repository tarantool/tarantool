## feature/config

* Added the `failover.replicasets.<replicaset_name>.max_data_loss` option
  for replica sets with synchronous replication. It lets the failover
  coordinator keep the replica set writable at the cost of losing confirmed
  transactions. For now the value doesn't limit the amount of lost data. By
  default, no confirmed transactions can be lost. The option works in Tarantool
  Enterprise Edition (gh-13952).
