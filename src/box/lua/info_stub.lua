-- luacheck: ignore 212 unused arguments: this file only holds annotations.

---The `box.info` submodule provides access to information about a running
---Tarantool instance.
---
---The `box.info` contents are dynamic, so it is not possible to iterate over
---its keys with `pairs()`. Use `box.info()` to build a table with all keys
---and values provided by the submodule.
---
---**Example:**
---
---```tarantoolsession
---tarantool> box.info()
------
---- version: 3.2.0-entrypoint
---  id: 2
---  ro: true
---  uuid: 5a879b0e-9b53-4053-980a-be1a39ad1166
---  pid: 12059
---  schema_version: 87
---  listen: 127.0.0.1:3303
---  status: running
---  vclock: {1: 1092}
---  uptime: 229
---  lsn: 0
---...
---```
---
---@class box.info
---@field version string The Tarantool version.
---@field id? number The numeric identifier of the instance.
---@field ro boolean Whether the instance is read-only.
---@field uuid? string The instance UUID.
---@field pid number The process ID.
---@field replicaset box.info.replicaset Information about the replica set.
---@field schema_version number The database schema version.
---@field listen? string The address the instance is bound to.
---@field replication_anon box.info.replication_anon Anonymous replicas.
---@field replication table<number, box.info.replication> Replication
---    statistics for all instances.
---@field ["package"] string The package name.
---@field hostname string The hostname of the machine.
---@field election box.info.election The leader election state.
---@field signature number The sum of LSN values.
---@field synchro box.info.synchro The synchronous replication state.
---@field status string The current instance state.
---@field sql table Information about the SQL prepared statement cache.
---@field vclock table<number, number> The vclock values.
---@field uptime number Seconds since the instance started.
---@field lsn number The latest WAL LSN.
---@field vinyl table Deprecated runtime statistics for vinyl.
---@field ro_reason? string The reason why the instance is read-only.
---@field memory box.info.memory Memory usage information.
---@field gc box.info.gc Garbage collector information.
---@field cluster box.info.cluster Cluster information.
---@field name? string The instance name.
---@field config box.info.config The instance configuration state.
---@operator call(any): table

---@class box.info.cluster
---@field name? string The cluster name.

---@class box.info.replicaset
---@field uuid? string The replica set UUID.
---@field name? string The replica set name.

---@class box.info.election
---@field state string The election state.
---@field term number The election term.
---@field vote number The ID of the node the current node votes for.
---@field leader number The leader node ID.
---@field leader_name? string The leader name.
---@field leader_idle? number Seconds since the last interaction with the
---    leader.

---@class box.info.replication
---@field id number The instance ID.
---@field uuid string The instance UUID.
---@field lsn number The latest WAL LSN.
---@field name? string The instance name.
---@field upstream? box.info.replication.upstream Upstream statistics.
---@field downstream? box.info.replication.downstream Downstream statistics.

---@class box.info.replication.upstream
---@field status string The replication status.
---@field idle number Seconds since the last event was received.
---@field peer string The upstream instance URI.
---@field lag number The replication lag.

---@class box.info.replication.downstream
---@field status string The replication status.
---@field idle number Seconds since the last event was sent.
---@field vclock table<number, number> The downstream vclock.
---@field lag number The replication lag.

---@class box.info.synchro
---@field queue box.info.synchro.queue The synchronous queue state.
---@field quorum number The synchronous replication quorum.

---@class box.info.synchro.queue
---@field owner number The queue owner ID.
---@field confirm_lag number The confirmation lag.
---@field term number The queue term.
---@field age number The queue age.
---@field len number The queue length.
---@field busy boolean Whether the queue is busy.

---@class box.info.replication_anon
---@field count number The number of anonymous replicas.

---@class box.info.memory
---@field data number Memory used for data.
---@field index number Memory used for indexes.
---@field cache number Memory used for caches.

---@class box.info.gc
---@field consumers table<string, table> Garbage collector consumers.

---@class box.info.config
---@field status string The configuration status.
---@field meta table The configuration metadata.
---@field alerts table Configuration alerts.
---@field hierarchy? table The group, replicaset and instance names.

return nil
