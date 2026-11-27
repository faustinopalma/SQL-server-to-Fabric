# SQL Server to Fabric: three lab topologies

The [FCI lab](../labs/fci/README.md) is the only scenario in scope for new deployment and failover validation. The standalone lab remains a historical baseline, and the AG pattern is included for comparison.

| Topology | Replication path | Failover test |
|---|---|---|
| [Standalone SQL Server 2022 VM](../README.md) | Native Fabric Mirroring over a VNet data gateway | Latency baseline without source failover. See the [measured results](../RESULTS.md). |
| Always On availability group (AG) | Native Fabric Mirroring connects to the primary through the AG listener | Reference design only. A failover test would move the primary between two synchronous replicas and verify that the same mirror catches up. |
| [SQL Server failover cluster instance (FCI)](../labs/fci/README.md) | An external publisher reads CDC through the FCI virtual name and writes to Fabric Open Mirroring | Azure infrastructure and Fabric destination created. Live failover tests await SQL Server installation media. |

## Availability group: the listener and CDC must both follow the primary

Use two independent SQL Server 2022 Developer instances with synchronous commit, automatic failover, and a WSFC witness. Point the Fabric source connection at the **AG listener**, and allow the VNet gateway subnet to reach its private SQL port. Create the Fabric SQL login on both replicas with matching SID and password. Run SQL Server Agent on both instances. CDC change tables follow the database, while the capture and cleanup jobs live in each instance's `msdb`. Configure both jobs locally and automate their activation on the primary and deactivation on the secondary.

Run a planned failover, then a loss-of-primary test from a synchronized state. Keep the Fabric item and its mirroring configuration in place. Measure SQL write recovery and analytical visibility separately. The test passes when the same mirrored table catches up to the exact source state without restarting the mirror or reseeding it.

## FCI: the same instance moves, and an external publisher feeds Fabric

An FCI moves one SQL Server instance between WSFC nodes. The instance uses the shared database files and retains its local SQL logins and Agent jobs. Microsoft excludes FCI sources from **native SQL Server Mirroring**. With **Open Mirroring**, a publisher reads the SQL Server CDC changes and writes batches to Fabric. The publisher manages reconnect, the CDC checkpoint, and ordered file delivery.

Keep the Open Mirroring item enabled during both failover tests. Verify the FCI's physical owner changes, SQL writes recover through its existing virtual name, and the same Fabric table converges without a reload. Separately test restarting the publisher with a staged batch after upload and before checkpoint advancement.

## Choose where to capture changes

When an analytics stack reads from an AG secondary and transforms the data into a separate warehouse, choose the source based on the data Fabric needs. For operational data, CDC must be configured on the writable primary before a custom publisher can read the captured changes from a readable secondary. For transformed data, evaluate CDC on the writable warehouse tables and check how the load process handles updates, deletes, and full refreshes. If the warehouse runs on an FCI, use a publisher or another ingestion path. Replicating warehouse tables leaves any downstream semantic models and cubes unchanged; plan their migration separately.

Microsoft Learn: [SQL Server Mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations) · [SQL Server mirroring setup](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-tutorial) · [CDC with availability groups](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/replicate-track-change-data-capture-always-on-availability) · [Open Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring).
