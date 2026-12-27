# Cluster replication and sharding in the core

* **Status**: In progress
* **Start date**: 09-11-2026
* **Authors**: Albert Skalt @askalt
* **Issues**: [#13888](https://github.com/tarantool/tarantool/issues/13888)

## Summary

The RFC introduces *cluster spaces*: spaces whose metadata is replicated to all
nodes of a cluster consisting of several replicasets. There are two kinds of
them:

- *Global* spaces, whose data is replicated to all nodes of the cluster.
- *Sharded* spaces, whose data is distributed over the replicasets (shards) by
  ranges of a sharding key, and a write to a shard is a replicaset
  transaction.

Metadata of cluster objects and data of global spaces are distributed through
the *cluster journal*: transactions written to the WAL of a dedicated
replicaset, the *chancellery*, are marked as cluster ones, committed
synchronously (Raft-based) by the chancellery quorum, and asynchronously
delivered to and applied on the other replicasets.

The RFC is split into several documents, see [documents](#documents). This
document describes the motivation and lists the documents with their
purposes.

## Terms

Common terms used by all the documents of the RFC:

- *Chancellery* -- the replicaset through which the cluster journal is
  written: cluster journal transactions are written to its WAL and committed
  by its quorum. It is fixed in the cluster configuration.
- *Chancellor* -- the current master of the chancellery, which executes
  cluster journal transactions. It is not elected separately: a chancellor
  change is a regular master change of the chancellery.

See [chancellor](cluster_replication.md#chancellor) for details.

## Background and motivation

### Sharding in the core

Currently sharding in Tarantool is provided outside of the core: by vshard,
crud and other modules and products built on top of Tarantool. The core does
not know that a space is sharded: the sharding metadata (bucket ids, the
routing, the sharding key) is maintained by the modules, and each of them
provides its own API for sharded data. This leads to several problems:

- Applications and connectors have to use a module-specific API instead of the
  regular space API, and each module solves the same problems (routing,
  protection of a request from a concurrent data move, rebalancing, schema
  consistency) on its own.
- The core cannot use the knowledge about sharding: for example, an IPROTO
  request cannot be routed to the right shard, and a C API for working with
  sharded data from other threads cannot be provided.
- Tools built on top of the core cannot rely on a common sharding model.

So it is proposed to support sharding in the core: the core knows that a
space is sharded and is responsible for its API, for the ranges of the
sharding key that the shards own, for routing requests and for moving ranges
between shards. Ranges allow expressing both range sharding and hash sharding
(consistent hashing). Existing vshard clusters must be upgradable to the new
model.

### Distribution of cluster objects

A sharded space consists of shards on different replicasets, but its
metadata (the format, the indexes, the sharding key) must be the same
everywhere. Currently each replicaset has its own schema and its own users:
replicasets of a cluster do not share any state, and DDL has to be executed on
each replicaset separately by external tools. Such a DDL is not atomic over
the cluster: a failure in the middle leaves replicasets with different
schemas, and there is no order of schema changes common for the cluster.

So a mechanism is needed to distribute metadata of cluster objects (spaces,
users, roles, grants, functions) over the cluster consistently: one writer
and an order of changes common for all replicasets. This document set
proposes the cluster journal for that. The same mechanism provides *global
spaces*, whose data is replicated to all nodes of the cluster. They are needed:

- to distribute system cluster objects, for example the cluster parameters
  and the registry of the cluster replicasets;
- to distribute metainformation of products built on top of Tarantool, for
  example definitions of custom cluster objects, consistently over the
  cluster;
- to distribute small tables (dictionaries) over the cluster.

## Detailed design

### Documents

Published documents:

| Document | Purpose |
| --- | --- |
| [cluster_replication.md](cluster_replication.md) | Cluster spaces and the distribution of their metadata: definition and restrictions of cluster spaces, cluster journal transactions, API and DDL, global spaces, the cluster journal (chancellery, chancellor, writing and applying cluster journal transactions, lagging replicasets, joining and excluding replicasets, upgrade and downgrade), `box.info.cluster`. Defines the notions all the other documents rely on. |
| [subscribe_confirmed.md](subscribe_confirmed.md) | The `IPROTO_SUBSCRIBE_TYPE` key of `IPROTO_SUBSCRIBE` and its `IPROTO_SUBSCRIBE_TYPE_CONFIRMED` type: the relay sends only confirmed transactions, parsing CONFIRM, ROLLBACK and PROMOTE in the WAL of the source. It is used by the subscription to the cluster journal. |
| [cluster_authentication.md](cluster_authentication.md) | Authentication and privileges: cluster users and replicaset users, the new default and the `type` option of `box.schema.user.create()`, identifiers, cluster and replicaset grants, dropping and renaming users, owners and privilege checks, configuration (the `global_credentials` section), converting a replicaset user into a cluster one. |

Documents in progress, which will be published later and added to this
document:

| Document | Purpose |
| --- | --- |
| Sharded spaces | The base document about sharding: ranges and the sharding key, key comparison rules, index restrictions, the initial split, configuration and API of sharded spaces, the `storage` and `router` roles, DDL, ranges bootstrap, shard methods and IPROTO requests, error codes, implementation of the basic IPROTO requests by the router. |
| Routing map | What a router stores about ranges, a C API to read the routing map from other threads, revisions, hints, range epochs, discovery, the router protocol, Lua API. |
| Ranges storage | Storage of range metadata, guarantees of discovery and fencing of a range move in synchronous and asynchronous replicasets. |
| Range references | Protecting a request from a range move, a C API of references, references on replicas and bound to a session, calling a function under a range reference, monitoring of references. |
| Triggers of cluster spaces | Global triggers through cluster functions, triggers of sharded spaces, writes from triggers, privileges, determinism and idempotency. |
| Privileges for sharding | Privileges on colocation groups and on the public API of shards, the sharding roles, connections between cluster nodes and the sharding user, checking client privileges on the router. |
| Colocation groups | The object that owns ranges and defines the sharding key and the initial split, its API and lifetime, bootstrap of a group and attaching spaces. |
| Rebalancer | Where it works, interaction with DDL, the algorithm of the first implementation, configuration, status, manual management of ranges; ideas of load-based balancing. |
| Upgrade from vshard | Upgrade of vshard clusters and backward compatibility: turning a space into a sharded one, bootstrap from a vshard layout, external routers. |
| Cluster transactions | A sketch of cluster transactions (2PC) for the next stages, interaction of 2PC with range moves, transactional methods. |
| Implementation stages | Goals and restrictions of each stage, the parts included in the first implementation. |

### Reading order

1. [cluster_replication.md](cluster_replication.md) -- cluster spaces and the
   distribution of their metadata;

   [subscribe_confirmed.md](subscribe_confirmed.md) -- the subscription to
   confirmed transactions only, on which the delivery of the cluster journal
   is based.
2. [cluster_authentication.md](cluster_authentication.md) -- cluster users
   and privileges. It can be read **almost independently** of the documents
   above: only the common [terms](#terms) are required.
3. The documents in progress, as they are published.

## Rationale and alternatives

The alternatives are described in the documents next to the decisions they
concern, for example the global Raft, a separate namespace for cluster spaces
and different identifiers of cluster spaces on replicasets in
[cluster_replication.md](cluster_replication.md#alternatives).
