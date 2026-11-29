# Native Fabric mirroring from a SQL Server 2022 availability group

This test connects the native Fabric SQL Server mirroring connector to a two-replica SQL Server 2022 Always On availability group (AG) through the AG listener and a Fabric VNet data gateway. Microsoft supports this topology: "Fabric Mirroring for SQL Server is only supported on a primary database of an availability group" ([limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations)). The runs repeat the [FCI tests](../fci/native-mirror-results.md) with the same workload, capacity and tools, so the two designs can be compared directly. [AG and FCI compared](../../docs/ag-vs-fci.md) explains the concepts behind the differences.

![Native Fabric mirroring from a SQL Server 2022 availability group through a VNet data gateway](../../docs/ag-native-mirror.svg)

## Result

One mirrored database stayed `Running` through a planned failover and an abrupt loss of the primary VM. Both tables stayed `Replicating`, the mirror was never restarted or reseeded, and the final source and Fabric aggregates matched exactly.

The planned failover interrupted client writes for 9 s and delayed delivery by about one batch cycle. When the primary VM was lost, writes resumed on the other replica after 19 s, but the feed to Fabric stopped. CDC capture cannot pass log that the lost synchronous replica has not hardened, so no change reached Fabric for 6 minutes, until the lab ran the `Relax` step. Without that step the feed would have resumed only when the lost replica returned.

## Setup

| Component | Configuration |
|---|---|
| Source | Two Marketplace SQL Server 2022 Developer VMs on Windows Server 2022, each with its own disks; WSFC with a file share witness on the lab domain controller; single subnet |
| AG | Database `AgMirrorLab`, synchronous commit, automatic failover, secondary not readable |
| Client access point | AG listener with a Standard internal load balancer IP; the probe answers on the primary replica |
| Gateway | The Fabric VNet data gateway of the FCI lab, in the same VNet |
| Fabric connection | SQL Server connection to the listener FQDN on port 1433, resolved by the domain DNS through the VNet; SQL authentication with a dedicated login, encryption `NotEncrypted` |
| Login | Created on both replicas with the same SID, so the database user maps after a failover |
| CDC | Change tables replicate with the database. Each instance has its own capture and cleanup jobs; a SQL Agent guard job on each instance enables and starts them on the primary and disables and stops them on the secondary every 10 s. Capture polling interval 1 s |
| Mirrored tables, capacity, workload | Same as the FCI test: `dbo.Orders` and `dbo.LoadEvents`, Fabric F2, 10 operations per second through the listener with idempotent retries |

The FCI test used the load balancer IP in the Fabric connection. This test used the listener name, which the gateway resolved through the VNet DNS servers.

## Measurements

The metrics are the same as in the FCI test: end-to-end latency to the SQL analytics endpoint, OneLake landing from the mirroring status API, and endpoint lag between the two. Client outage is the longest time one write spent retrying, from its first failed attempt to success. The longest commit gap is the largest interval between consecutive `LoadEvents` commit times and also includes time a write spent waiting before its first attempt failed.

| Run | Operations | Client retries | Longest client outage | Longest commit gap | Commits per replica | End-to-end p50 / p95 / max | OneLake landing p50 / p95 / max | Endpoint lag p50 / max | Longest gap between batches |
|---|---|---|---|---|---|---|---|---|---|
| Baseline, no failover, 300 s | 3,000 | 0 | none | 0.2 s | ag1: 3,000 | 62 / 98 / 113 s | 49 / 78 / 84 s | 2.5 / 62 s | 62 s |
| Planned failover at about +135 s, 420 s | 4,200 | 2 | 9.3 s | 9.6 s | ag1: 1,323; ag2: 2,877 | 73 / 108 / 120 s ¹ | 53 / 124 / 145 s | – ¹ | 92 s |
| Primary VM stopped without guest shutdown at +150 s, 420 s | 4,200 | 4 | 18.9 s | 33.9 s | ag2: 1,564; ag1: 2,636 | 446 / 633 / 654 s ² | 194 / 369 / 404 s ² | 96 / 629 s ² | 354 s ² |

¹ The watcher stopped early during this run and a second watcher started after the workload had ended. End-to-end figures cover the 2,246 events observed live; landing figures cover all 4,200 events, because they come from the status API.

² Includes the CDC stall described below, which lasted until the lab intervened about 6 minutes after the failure.

### Planned failover

The `Failover` phase ran `ALTER AVAILABILITY GROUP ... FAILOVER` on the synchronized secondary. The command took 5 s, and the listener answered from the new primary 5.1 s after it started. The client saw a 9.3 s outage. Fabric needed no action: one batch interval stretched to 92 s, and the next batches carried changes committed on the new primary.

### Loss of the primary

The primary VM (ag2) was powered off without guest shutdown about 150 s into the workload. The table shows the sequence, from the workload result, the `Status` and `Diagnose` phases and the mirroring status API.

| Time after power-off | Event |
|---|---|
| 0 s | Power-off requested for ag2 |
| 7 s | Last commit captured by CDC before the stall |
| 33 s | ag1 changes from `RESOLVING` to `PRIMARY` |
| 41 s | First write acknowledged by ag1 |
| 57 s | Last Fabric batch before the stall |
| 1 min 51 s | `Status`: writes continue on ag1, `LastCapturedCommit` still the commit at 7 s, ag2 `DISCONNECTED`, `NOT SYNCHRONIZING` |
| 4 min 31 s | Workload ends |
| 5 min 29 s | `Status`: CDC scans run, `LastCapturedCommit` unchanged |
| about 6 min 18 s | `Relax`: ag2 set to asynchronous commit and manual failover, trace flag 1448 on |
| 6 min 51 s | Fabric batch with all remaining rows |
| 7 min 15 s | `Status`: `LastCapturedCommit` equals the last source commit |
| 7 min 48 s | ag2 started again; it rejoins as secondary 16 s later |
| 10 min 58 s | `Restore`: both replicas synchronous with automatic failover, trace flag off; both `SYNCHRONIZED` shortly after |

Capture stopped because it processes only log that every synchronous secondary has hardened, and the only secondary was down. The new primary kept accepting writes, so the source was available while Fabric fell behind. In this run the stall lasted from the commit at 7 s until `Relax` about 6 minutes later, a duration set by the test procedure. In production it lasts until an operator or automation relaxes the replica, or until the replica returns. Once capture resumed, Fabric landed the backlog in one batch about 30 s later.

The SQL analytics endpoint showed no new rows of this run until about 7.5 minutes after the power-off, including the rows that had landed in OneLake in the 2.5 minutes before it and the 30 s after it. The watcher's queries succeeded throughout and its loop ran normally, so the endpoint itself held them back; the cause was not determined. In the baseline, endpoint lag was 2.5 s at the median.

One write committed on ag2 just before the power-off, but the client did not receive the acknowledgment. Its retry on ag1 found the operation ID already stored and did not apply it again, so the workload attributed that write to ag1 while `LoadEvents` shows ag2. The row count confirms that no change was applied twice.

### Parity after all runs

Aggregates over all runs, including a warm-up run of 3,000 operations, read from the source through the listener and from the Fabric SQL analytics endpoint:

| Measure | Source | Fabric |
|---|---|---|
| `Orders` rows | 3,601 | 3,601 |
| Sum of `OrderId` | 715,830,001 | 715,830,001 |
| Sum of `Amount` | 43,210.00 | 43,210.00 |
| `LoadEvents` rows | 14,400 | 14,400 |
| Maximum `EventId` | 22,637 | 22,637 |

`processedRows` for `LoadEvents` grew from 3,000 to 6,000, 10,200 and 14,400 across the runs without a restart, so no failover caused a reseed. The maximum `EventId` exceeds the row count because each failover discards the identity values the old primary had cached, as with the FCI.

## Operational findings

- **The connection follows the listener.** The Fabric connection names the listener, and the internal load balancer probe sends traffic to the primary, so the mirror reconnected after both failovers without changes. Microsoft documents one exception: if a replica is removed from the AG, the databases on it go to `RESTORING`, and mirroring set up on a former primary needs to be enabled again ([Fabric mirroring and availability groups](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server#fabric-mirroring-and-always-on-availability-groups)).
- **Every replica needs the instance-level setup.** The Fabric login with the same SID, the CDC jobs and the guard job exist on both replicas. `sp_cdc_add_job` needs a writable database, so each replica receives its jobs while it is primary.
- **Losing a synchronous replica pauses the feed.** Capture waits for every synchronous secondary, so a runbook or alert should switch the lost replica to asynchronous commit with trace flag 1448 on, then restore the settings when the replica returns. The lab tested two replicas only.
- **Marketplace images need extra preparation.** The SQL Server 2022 image does not make `NT AUTHORITY\SYSTEM` sysadmin and keeps the name of the machine it was generalized on. The [runbook](README.md) describes the fixes.
- **Long orchestration needs token refresh.** A runner polling a long Run Command failed with an expired ARM token, and the watcher's status API calls returned 401 after 24 minutes. Both now refresh their tokens every 5 minutes.

## Applying the result to an on-premises AG

The network requirements match the FCI case: the VNet data gateway needs a route to the listener (ExpressRoute or site-to-site VPN) and DNS that resolves the listener name, or an on-premises data gateway can be used instead. For a multi-subnet AG, the gateway must try every listener IP; this lab did not test it. The certificate point from the FCI test applies here too: test with `Encrypted` and a CA-issued certificate before production.

Open points before relying on native mirroring for an AG:

1. An automated runbook for the relax and restore steps, and the behavior with three or more replicas.
2. An asynchronous disaster recovery replica: with trace flag 1448 capture passes it, so after a forced failover to it Fabric can hold changes that the new primary never received.
3. The SQL analytics endpoint delay seen after the stall.
4. Initial snapshot duration and throughput at production size, and repeated runs, since each scenario ran once.

## Reproduce

Prerequisites: the AG from the [lab runbook](README.md) is configured, the capacity is running, and `AZURE_CONFIG_DIR` points to the authorized profile. Results stay in `private/ag-<prefix>/results/`.

```powershell
# Watcher first, then the workload on the DC
.\labs\fci\Watch-FciNativeMirror.ps1 -Prefix <prefix> -Lab ag -Label ag-loss -AfterEventId <last event id> `
    -ExpectedMaxEventId 99999999 -DurationSeconds 1800
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole DC -Phase Workload -DomainUser `
    -FirstOrderId 300000 -WorkloadSeconds 420 -WorkloadRate 10

# At about +150 s: planned failover from a node, or abrupt loss of the primary VM
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole Node2 -Phase Failover -DomainUser
az vm stop -g <resource group> -n <primary vm> --skip-shutdown

# During the outage, from the surviving node: stall evidence, then mitigation
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Status -DomainUser
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Relax -DomainUser

# After the replica is back
az vm start -g <resource group> -n <primary vm>
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Restore -DomainUser
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Diagnose -DomainUser
.\labs\fci\Measure-FciLanding.ps1 -Prefix <prefix> -Lab ag -Label ag-loss -BaseRows <processedRows before the run>
```

The watcher stops when it reaches `-ExpectedMaxEventId`. A failover makes the identity jump, so failover runs use a large value and end on `-DurationSeconds`.
