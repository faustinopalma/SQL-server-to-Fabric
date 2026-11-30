# SQL Server Always On availability group to Microsoft Fabric

This lab mirrors a database in a two-replica SQL Server 2022 Always On availability group (AG) into Fabric with the native SQL Server mirroring connector. Fabric connects through the AG listener and a Fabric VNet data gateway. The lab repeats the [FCI tests](../fci/native-mirror-results.md) (baseline, planned failover, abrupt loss of the primary) so that the two high-availability designs can be compared on the same workload, capacity and measurement tools.

- [Results](native-mirror-results.md): measurements, parity and operational findings.
- [AG and FCI compared](../../docs/ag-vs-fci.md): concepts, failover behavior and the CDC capture rules that matter for Fabric.

![Native Fabric mirroring from a SQL Server 2022 availability group through a VNet data gateway](../../docs/ag-native-mirror.svg)

## Architecture

The AG lab shares the resource group, VNet, domain controller, Fabric workspace and VNet data gateway with the [FCI lab](../fci/README.md). It adds:

| Component | Configuration |
|---|---|
| Replicas | Two Marketplace SQL Server 2022 Developer VMs on Windows Server 2022 (`sql2022-ws2022/sqldev-gen2`) in an availability set, each with its own disks and private NIC only |
| Cluster | A separate WSFC with a file share witness on the domain controller; no shared storage |
| AG | One database, synchronous commit, automatic failover, automatic seeding, secondary not readable |
| Listener | Virtual network name with a static IP; a Standard internal load balancer with floating IP sends TCP 1433 to the replica that answers the health probe, which is the primary |
| CDC | Change tables replicate with the database; capture and cleanup jobs exist on both instances, and a SQL Agent guard job keeps them active only on the primary |
| Fabric | A SQL Server connection to the listener FQDN through the VNet gateway, a dedicated SQL login created on both replicas with the same SID, and a mirrored database for `dbo.Orders` and `dbo.LoadEvents` |

## Provision and configure

Prerequisites: the FCI lab domain controller, VNet and VNet data gateway exist (`labs\fci\New-FciInfrastructure.ps1` and `labs\fci\New-FciNativeMirror.ps1`), the domain controller is running, and `AZURE_CONFIG_DIR` points to the authorized Azure CLI profile. Configuration, credentials and results are written to the Git-ignored `private/ag-<prefix>/` folder.

[Manual setup: AG](../../docs/manual-setup/ag.md) gives the same build as individual Azure CLI commands, with a diagram for each step.

Guest configuration runs through Azure managed Run Command with `.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole <DC|Node1|Node2> -Phase <phase>`. Phases marked `-DomainUser` run as a scheduled task under the lab domain administrator, which is sysadmin on both instances.

| Step | Command | Purpose |
|---|---|---|
| 1 | `.\labs\ag\New-AgInfrastructure.ps1 -Prefix <prefix>` | Internal load balancer for the listener, availability set, NICs and the two SQL VMs |
| 2 | `-HostRole Node1 -Phase Join`, same for `Node2`, then restart both VMs | Failover Clustering feature, firewall rules (SQL from the cluster and gateway subnets, endpoint 5022, probe), domain join |
| 3 | `-HostRole Node1 -Phase Prepare`, same for `Node2` | Mixed authentication, `@@SERVERNAME` fix, the domain administrator as sysadmin, SQL Agent automatic start, the Fabric login with the shared SID |
| 4 | `-HostRole Node1 -Phase Cluster -DomainUser` | WSFC with both nodes and a static IP |
| 5 | `-HostRole DC -Phase Witness`, then `-HostRole Node1 -Phase Quorum -DomainUser` | File share witness |
| 6 | `-HostRole Node1 -Phase Hadr -DomainUser`, same for `Node2` | Always On enabled, `Hadr_endpoint` on 5022, `CONNECT` granted to the partner's computer account |
| 7 | `-HostRole Node1 -Phase Primary -DomainUser` | Database from [source.sql](../fci/source.sql) with CDC (capture polling 1 s), full backup, AG `AgLab` |
| 8 | `-HostRole Node2 -Phase Secondary -DomainUser` | Join and automatic seeding |
| 9 | `-HostRole Node1 -Phase Listener -DomainUser` | Listener with the load balancer IP and probe port |
| 10 | `-HostRole Node1 -Phase CdcJobs -DomainUser`; run `-Phase Failover` from the DC, `-HostRole Node2 -Phase CdcJobs -DomainUser`, then fail back | Local CDC jobs and the role guard on each instance |
| 11 | `-HostRole Node1 -Phase Health -DomainUser` | AG state, listener, CDC job state on both replicas |
| 12 | `.\labs\fci\New-FciNativeMirror.ps1 -Prefix <prefix> -Lab ag -DisplayName AgNativeMirror -Server <listener FQDN> -AllowUnencryptedSql` | Fabric connection and mirrored database on the existing gateway |

Notes on the Marketplace image:

- **SYSTEM is not sysadmin.** The current image does not grant `NT AUTHORITY\SYSTEM` the sysadmin role, so a Run Command running as SYSTEM cannot configure SQL. `Prepare` stops SQL Server, starts it in single-user mode restricted to one application name, where local administrators are sysadmin, adds the domain administrator, and restarts the service normally. Later SQL phases use `-DomainUser`.
- **Server name.** The image was generalized under another host name. `Prepare` renames the instance so that `@@SERVERNAME` matches the computer name, which the AG replica definitions require.
- **Endpoint identity.** SQL Server runs as `NT Service\MSSQLSERVER` and authenticates to the partner endpoint as the computer account (`DOMAIN\node$`); `Hadr` creates that login and grants `CONNECT` on the endpoint.
- **CDC jobs on a new instance.** `msdb.dbo.cdc_jobs` exists only after `sp_cdc_add_job` has run once on the instance, and `sp_cdc_add_job` needs a writable database. Each instance therefore gets its jobs while it is primary, which is why step 10 includes a failover.

## Run the tests

Use a distinct starting order ID for each run and start the watcher before the workload, so that the first visibility of every event is observed.

1. **Baseline.** `.\labs\fci\Watch-FciNativeMirror.ps1 -Prefix <prefix> -Lab ag -Label ag-baseline -AfterEventId <last event id>` and `-HostRole DC -Phase Workload -DomainUser -FirstOrderId <id> -WorkloadSeconds 300 -WorkloadRate 10`.
2. **Planned failover.** Repeat with `-WorkloadSeconds 420`. At about +150 s run `-HostRole Node2 -Phase Failover -DomainUser` (any host works; a node avoids queuing behind the workload on the DC). The phase issues `ALTER AVAILABILITY GROUP ... FAILOVER` on the synchronized secondary and reports when the listener answers from the new primary.
3. **Loss of the primary.** Repeat. At about +150 s stop the primary VM without guest shutdown (`az vm stop --skip-shutdown`). WSFC fails over automatically. Run `-HostRole <surviving node> -Phase Status -DomainUser` to compare `LastCapturedCommit` with `LastSourceCommitUtc`; the DC is busy with the workload. While the old primary is down, CDC capture cannot advance (see [CDC capture](../../docs/ag-vs-fci.md#cdc-capture-waits-for-every-synchronous-secondary)).
4. **Mitigation.** `-HostRole <surviving node> -Phase Relax -DomainUser` switches the missing replica to asynchronous commit with manual failover and enables trace flag 1448, which lets capture continue. After the replica returns and resynchronizes, `-Phase Restore -DomainUser` restores synchronous commit and automatic failover and turns the trace flag off.
5. **Evidence.** `.\labs\fci\Measure-FciLanding.ps1 -Prefix <prefix> -Lab ag -Label <label> -BaseRows <processedRows before the run>`, `-Phase Status` for source aggregates, and `-Phase Diagnose` for replica states and the role-change lines of each error log.

## Shut down

Deallocate the VMs with `.\labs\fci\Set-FciPower.ps1 -Prefix <prefix> -Lab ag -Action Stop` and pause the capacity with `-CapacityOnly` if no other lab uses it. Start both replicas together when resuming, then run `-Phase Health -DomainUser` and check that the mirror returns to `Running`.

References: [AG prerequisites](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/prereqs-restrictions-recommendations-always-on-availability) · [AG listener with an Azure load balancer](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/availability-group-load-balancer-portal-configure) · [CDC with availability groups](https://learn.microsoft.com/en-us/sql/database-engine/availability-groups/windows/replicate-track-change-data-capture-always-on-availability) · [SQL Server mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations).
