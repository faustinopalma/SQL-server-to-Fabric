# Always On availability groups and failover cluster instances

SQL Server offers two high-availability designs on a Windows Server Failover Cluster (WSFC): the failover cluster instance (FCI) and the Always On availability group (AG). Both keep a database service available when a server fails, but they protect different things and behave differently for change data capture (CDC), which Fabric mirroring of SQL Server 2016–2022 relies on. This page explains the concepts and summarizes what the two labs measured with the same workload, capacity and tools.

- [FCI lab](../labs/fci/README.md) and [FCI results](../labs/fci/native-mirror-results.md)
- [AG lab](../labs/ag/README.md) and [AG results](../labs/ag/native-mirror-results.md)

## Architecture

![FCI and AG side by side: one instance on shared storage, or one instance per node with replicated databases](ag-vs-fci-concepts.svg)

An **FCI** is one SQL Server instance installed on several WSFC nodes. Only the owner node runs it. The databases, including `master` and `msdb`, live on storage that every node can attach: a SAN LUN, Storage Spaces Direct, an Azure shared disk or a file share. A failover moves the whole instance: the cluster attaches the storage to another node and starts SQL Server there. Clients connect to a virtual network name (VNN).

An **AG** groups user databases that a primary replica ships, as log records, to one or more secondary replicas. Every replica is a separate SQL Server instance with its own storage, so each AG database exists once per replica. A failover changes roles: a secondary that has already applied the log becomes primary. Clients connect to the AG listener.

| Aspect | FCI | AG |
|---|---|---|
| Unit of failover | The whole instance: all databases, logins, SQL Agent jobs, linked servers | The databases in the AG; each instance keeps its own `master` and `msdb` |
| Copies of the data | One, on shared storage | One per replica, on separate storage |
| Storage failure | Not covered: the shared storage needs its own redundancy | Covered: the other replica holds an independent copy |
| Instance objects | Move with the instance | Must exist on every replica: logins with the same SID, Agent jobs, credentials. SQL Server 2022 contained AGs can replicate them; the lab used a regular AG |
| Failover work | Storage arbitration, service start, crash recovery of every database, cold buffer cache | Role change on a running instance whose log is already redone; only in-flight transactions are undone |
| Commit cost | Local log write | With synchronous commit, each commit also waits for the secondary to harden the log |
| Secondary use | Passive nodes run nothing | Secondaries can serve reads and backups (Enterprise edition); Basic AGs in Standard edition cannot |
| Client access in Azure | VNN with an internal load balancer IP, or a distributed network name | Listener with an internal load balancer IP, or a distributed network name |
| Disaster recovery | Needs storage replication or a separate technology across sites | Asynchronous replicas or distributed AGs in another region |
| Editions | Standard: two nodes. Enterprise: more nodes | Standard: Basic AG, two replicas, one database per AG. Enterprise: up to nine replicas, five synchronous |

The two designs combine: an FCI can host an AG replica, which adds a second copy of the data to an FCI-based deployment. The [AG of two FCIs](../labs/nested/ag-fci.md) lab mirrors such a group from the primary and from the secondary; [native mirroring from an AG secondary](native-mirroring-from-ag-secondary.md) gives the setup and the path of a change in that case.

## Failover

![Failover sequence of an FCI and of an AG, with the client write outages measured in the labs](ag-vs-fci-failover.svg)

During an FCI failover, the cluster takes the shared disk offline on one node and brings it online on another. SQL Server then starts and runs crash recovery for every database before it accepts connections. The time grows with the amount of log to redo and undo, and the buffer pool starts empty.

During an AG failover, the target secondary is already running and has redone the log. The cluster moves the AG role, the secondary undoes in-flight transactions and opens the databases read-write. With synchronous commit the failover loses no committed transaction. With asynchronous commit a forced failover can lose the last transactions the secondary had not received.

In both labs, the client reconnected through the same name and IP, because the internal load balancer probe follows the owner node (FCI) or the primary replica (AG).

## CDC and Fabric mirroring

![CDC on an AG: capture jobs follow the primary, and capture waits for every synchronous secondary](ag-cdc-capture.svg)

Fabric mirroring of SQL Server 2016–2022 reads the CDC change tables. CDC has two parts. The change tables and the capture restart point are inside the user database. The capture and cleanup jobs are SQL Agent jobs in `msdb`.

**FCI.** `msdb` is on the shared storage and moves with the instance. After a failover, SQL Server Agent starts on the new owner and the capture job resumes from the restart point in the database. Nothing needs to be configured per node.

**AG.** The change tables replicate with the database, but `msdb` does not. Microsoft's guidance is to create the capture and cleanup jobs on each replica, to keep them disabled while the replica is secondary and to enable them when it becomes primary. The lab does this with `sp_cdc_add_job` on each replica, run while that replica is primary, plus a guard job on both instances. Every 10 seconds the guard enables and starts the CDC jobs on the primary and disables and stops them on a secondary. Fabric needs the same login, with the same SID, on every replica so that the database user maps after a failover.

### CDC capture waits for every synchronous secondary

CDC capture uses the same log reader rules as transactional replication. On an AG database it processes only log records that all secondary replicas have hardened, so that a failover never exposes changes the new primary does not have. Trace flag 1448 lets capture pass asynchronous secondaries, but capture always waits for synchronous ones.

With two synchronous replicas, losing the primary leaves the new primary without a reachable secondary. Writes continue, because a disconnected secondary no longer holds up commits, but capture stops at the last log record the old primary hardened. Fabric receives no new changes until one of these happens:

- the replica returns and catches up;
- the replica is switched to asynchronous commit and trace flag 1448 is on (the lab `Relax` phase);
- the replica is removed from the AG.

An FCI has no such dependency, because it has only one copy of the log.

In the lab, capture stopped at the last commit before the primary VM was powered off, while the new primary kept accepting writes. After `Relax`, capture caught up within a minute and Fabric landed the backlog in one batch.

## Lab comparison

Both labs used SQL Server 2022 Developer on `Standard_D2s_v5` VMs in the same VNet, the same Fabric VNet data gateway and F2 capacity, the same two tables and a workload of 10 operations per second.

| Measure | FCI | AG |
|---|---|---|
| Steady-state OneLake landing, p50 / p95 / max | 50 / 78 / 87 s | 49 / 78 / 84 s |
| Steady-state end-to-end to the SQL analytics endpoint, p50 / p95 / max | 68 / 101 / 116 s | 62 / 98 / 113 s |
| Planned failover: longest client outage | 14.1 s | 9.3 s |
| Planned failover: longest gap between Fabric batches | 119 s | 92 s |
| Primary node lost: longest client outage | 24.8 s | 18.9 s |
| Primary node lost: longest gap between source commits | 40 s | 33.9 s |
| Primary node lost: feed to Fabric | Continued; longest gap between batches 105 s | Stopped until the lost replica was relaxed, 6 minutes in the lab; longest gap between batches 354 s |
| Manual steps after node loss | None | `Relax` during the outage, `Restore` after the replica returned |
| Mirror state, reseed, final parity | `Running`, no reseed, exact | `Running`, no reseed, exact |

Steady-state landing is the same for both, because the F2 batch cycle sets it. The AG recovered client writes faster in both failover types, because its secondary was already running with the log redone. The FCI kept the feed to Fabric running after a node loss, while the AG needed an intervention. Each scenario ran once; differences of a few seconds are within run-to-run variation.

### Under heavy load

The [stress tests](../labs/stress/stress-results.md) repeated these scenarios at about 200 transactions per second (9,000 row changes per second) on the same small VMs. Both topologies kept the mirror `Running` with exact parity through every fault, and the differences above grew:

- After an FCI move or node loss, Fabric resumed within minutes. After an AG failover, Fabric landed nothing for up to 21 minutes, and with three failovers 3 minutes apart nothing landed until the load ended.
- After the loss of the AG primary, capture stopped and the log could not truncate until the replica returned; the last orders reached Fabric 53 minutes after the load ended.
- The FCI hit a storage limit instead. With the default three-day CDC retention, the change tables grew to 60 million rows, Fabric's key-based reads no longer fitted in memory, and the shared disk, which has no host caching or bursting, saturated. A short CDC retention removed the problem.

![Throughput, CDC capture lag and log use during the node-loss runs](stress-node-loss.svg)

## Choosing between them for Fabric mirroring

- **Support.** Microsoft supports Fabric mirroring from the primary database of an AG, through the listener. FCIs are listed as unsupported, although the FCI lab mirrored through failovers without reseed.
- **Data protection.** An AG adds an independent copy of the data and a path to disaster recovery; an FCI depends on the redundancy of its shared storage.
- **Operations.** An FCI keeps CDC jobs, logins and other instance objects in one place. An AG needs them on every replica, kept in step by automation such as the guard job.
- **Feed continuity.** With synchronous replicas, the loss of a replica pauses the feed to Fabric until the replica returns or is switched to asynchronous commit. An alert with a runbook for the `Relax` and `Restore` steps keeps the pause short. An FCI does not have this dependency. Under heavy load each AG failover also pauses Fabric for several minutes, while after an FCI move the feed resumes sooner.
- **Storage.** Fabric reads the CDC change tables by key. On an FCI those reads share the limits of an uncached shared disk with the log writes, so keep CDC retention short and provision the shared disk for both. AG replicas use their own disks with host caching.
- **Gateway sizing.** Each VNet data gateway member consumes 4 CU in either topology; size the capacity for the members plus the analytical queries.

References: [Failover cluster instances](https://learn.microsoft.com/en-us/sql/sql-server/failover-clusters/windows/always-on-failover-cluster-instances-sql-server) · [Availability groups overview](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/overview-of-always-on-availability-groups-sql-server) · [Contained availability groups](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/contained-availability-groups-overview) · [CDC with availability groups](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/replicate-track-change-data-capture-always-on-availability) · [Fabric mirroring and availability groups](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server#fabric-mirroring-and-always-on-availability-groups) · [Fabric SQL Server mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations).
