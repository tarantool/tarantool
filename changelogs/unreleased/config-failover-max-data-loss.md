## feature/config

* Added the `failover.replicasets.<replicaset_name>.max_data_loss` option
  for replicasets with synchronous replication (`synchro_mode: true`). It
  lets the failover coordinator keep the replicaset writable at the cost of
  losing about the last `max_data_loss` seconds of confirmed transactions.
  By default, no confirmed transactions can be lost. The option works in
  Tarantool Enterprise Edition.
