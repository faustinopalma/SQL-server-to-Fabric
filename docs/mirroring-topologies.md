# SQL Server to Fabric: lab topologies

The [FCI lab](../labs/fci/README.md) and the [AG lab](../labs/ag/README.md) test native mirroring through failovers with the same workload and tools; [AG and FCI compared](ag-vs-fci.md) explains the differences. The [stress tests](../labs/stress/README.md) repeat them on the smallest sizes under heavy load, and the [nested lab](../labs/nested/README.md) runs SQL Server 2022 and SQL Server 2025 FCIs on on-premises-like servers. The standalone lab remains the latency baseline.

![Five labs with the same workload](labs-overview.svg)

| Topology | Replication path | Failover test |
|---|---|---|
| [Standalone SQL Server 2022 VM](../README.md) | Native Fabric Mirroring over a VNet data gateway | Latency baseline without source failover. See the [measured results](../RESULTS.md). |
| [Always On availability group (AG)](../labs/ag/README.md) | Native Fabric Mirroring connects to the primary through the AG listener over a VNet data gateway (supported) | Tested: the same mirror survived a planned failover and an abrupt loss of the primary without reseed and with exact parity. After the node loss, CDC capture waited for the lost synchronous replica until it was switched to asynchronous commit. See the [AG results](../labs/ag/native-mirror-results.md). |
| [SQL Server failover cluster instance (FCI)](../labs/fci/README.md) | Native Fabric Mirroring over a VNet data gateway (documented as unsupported, tested in the lab), or an external publisher that reads CDC through the FCI virtual name and writes to Fabric Open Mirroring | Native path tested: the same mirror survived a planned move and an abrupt node loss without reseed and with exact parity. See the [FCI results](../labs/fci/native-mirror-results.md). Open Mirroring path tested with the lab's Rust publisher through the same faults plus publisher crashes, a OneLake outage, DDL and a CDC retention gap; see the [publisher results](../labs/fci/publisher-results.md). |
| [Nested FCIs on Hyper-V guests](../labs/nested/README.md) | SQL Server 2022: native mirroring with CDC through an on-premises data gateway cluster. SQL Server 2025: change feed published to OneLake with the Arc identity of the owner node; the gateway carries the control connection | Tested: planned moves, node power-off, network loss, storage path and SAN loss, gateway member loss and node identities without a workspace role, all without reseed and with exact parity. See the [nested results](../labs/nested/results.md). |

## Availability group: the listener and CDC must both follow the primary

Use two independent SQL Server 2022 Developer instances with synchronous commit, automatic failover, and a WSFC witness. Point the Fabric source connection at the **AG listener**, and allow the VNet gateway subnet to reach its private SQL port. Create the Fabric SQL login on both replicas with matching SID and password. Run SQL Server Agent on both instances. CDC change tables follow the database, while the capture and cleanup jobs live in each instance's `msdb`. Configure both jobs locally and automate their activation on the primary and deactivation on the secondary.

In the [AG lab](../labs/ag/native-mirror-results.md), a guard job on each replica enables the CDC jobs on the primary every 10 s. The mirror stayed `Running` through a planned failover (9.3 s client outage) and the loss of the primary VM (18.9 s), with no reseed and exact parity. After the node loss, CDC capture stopped, because it processes only log that every synchronous secondary has hardened; Fabric received no changes for 6 minutes, until the lost replica was switched to asynchronous commit with trace flag 1448. Plan an alert and a runbook for that step.

## FCI: the same instance moves behind one virtual name

An FCI moves one SQL Server instance between WSFC nodes. The instance uses the shared database files and retains its local SQL logins, Agent jobs and CDC configuration. Microsoft excludes FCI sources from **native SQL Server Mirroring**, so two paths were considered:

- **Native mirroring through a VNet data gateway, outside the support statement.** The gateway connects to the load balancer IP that follows the owner node. In the lab, one mirrored database stayed `Running` through a planned move (14.1 s client outage) and an abrupt node loss (24.8 s); each failover delayed delivery by about one batch cycle, with no reseed and exact parity. A production decision needs Microsoft's position on support; see the [FCI results](../labs/fci/native-mirror-results.md).
- **Open Mirroring.** A publisher reads the SQL Server CDC changes and writes batches to Fabric. The publisher manages reconnect, the CDC checkpoint and ordered file delivery, and must be built or bought to enterprise standards. The lab's [Rust publisher](../labs/fci/publisher-rs/README.md) connects through the virtual name, holds a SQL application lock that moves with the instance, and resumed about one second after the instance came online on the new owner; see the [publisher results](../labs/fci/publisher-results.md).

The [nested lab](../labs/nested/results.md) tested the native path on on-premises-like servers. Without a load balancer, each FCI address moves to the new owner by ARP, and an on-premises data gateway cluster connects to the FCI network name. Both mirrors held through every failover, storage and gateway fault. With SQL Server 2022, an outage of every gateway member froze replication while the mirror still reported `Running`; SQL Server 2025 kept publishing to OneLake during the same outage, because it writes the changes to the landing zone itself.

![SQL Server 2022 sends changes through the gateway; SQL Server 2025 publishes them to OneLake itself](sql2022-vs-sql2025-data-path.svg)

For either path, keep the Fabric item enabled during failover tests. Verify the FCI's physical owner changes, SQL writes recover through the existing virtual name, and the same Fabric table converges without a reload. For Open Mirroring, also test restarting the publisher with a staged batch after upload and before checkpoint advancement.

## Choose where to capture changes

When an analytics stack reads from an AG secondary and transforms the data into a separate warehouse, choose the source based on the data Fabric needs. For operational data, CDC must be configured on the writable primary before a custom publisher can read the captured changes from a readable secondary. For transformed data, evaluate CDC on the writable warehouse tables and check how the load process handles updates, deletes, and full refreshes. If the warehouse runs on an FCI, use one of the two FCI paths above or another ingestion path. Replicating warehouse tables leaves any downstream semantic models and cubes unchanged; plan their migration separately.

Microsoft Learn: [SQL Server Mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations) · [SQL Server mirroring setup](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-tutorial) · [CDC with availability groups](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/replicate-track-change-data-capture-always-on-availability) · [Open Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring).
