## feature/config

* Added the `failover.replicasets.<replicaset_name>.max_data_loss` option
  for replicasets with synchronous replication (`synchro_mode: true`). It
  sets how many seconds of the latest confirmed transactions the failover
  coordinator may lose to keep the replicaset writable. By default, no
  confirmed transactions can be lost. The option works in Tarantool
  Enterprise Edition.
