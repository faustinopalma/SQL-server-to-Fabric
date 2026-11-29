# Nested lab results: FCIs on on-premises-like servers

Both FCIs stayed mirrored through every test: planned moves, power loss of the owner node, loss of the owner's network, loss of a storage path and of the SAN, loss of one and then both gateway members, and removal of the Fabric permissions of the SQL Server 2025 node identities. Every run ended with exact parity between source and Fabric and without a reseed. The only manual action came after an unplanned pause of the Fabric capacity, when replication had to be started again.

With both gateway members stopped, SQL Server 2025 kept publishing to Fabric and SQL Server 2022 waited for the gateway to return.

The lab and its build are described in [README.md](README.md); the reasons for each test are in the [design](../fci/nested-lab-design.md#tests).

## Setup

| Component | Configuration |
|---|---|
| Sources | `SQL22\INST22`, SQL Server 2022 Developer RTM; `SQL25\INST25`, SQL Server 2025 Developer RTM. Two-node cluster `SQLCLU`, single subnet, iSCSI LUNs over two storage switches with MPIO, file share witness |
| Client access point | Network name and IP of each FCI; the IP moves between nodes by ARP on the Hyper-V switch, with no load balancer |
| Gateway | On-premises data gateway cluster with two members (GW01, GW02) |
| Fabric connections | FCI network name and fixed port, SQL login, encryption `Encrypted` with the domain CA certificate validated by the gateway |
| Mirrors | `NestedFci22`, source type `MSSQL` (CDC); `NestedFci25b`, source type `SqlServer2025` (change feed published by SQL Server with the Arc managed identity) |
| Mirrored tables | `dbo.Orders` (insert, update, delete) and `dbo.LoadEvents` (append-only log of the committing node and commit time of every operation) |
| Workload | 10 operations per second on each FCI, from DC01 through the network names; each operation keeps its GUID across client retries |
| Measurement | The watcher polls `LoadEvents` through the SQL analytics endpoint: latency is the time from commit to visibility in the endpoint |

## Measurements

| Test | Faults | Events (source / Fabric) | Latency p50 / p95 / max | Longest commit gap | Commits per node |
|---|---|---|---|---|---|
| 0, SQL 2022 | none | 6,004 / 6,004 | 88 / 315 / 345 s | – | SQLN2: 6,004 |
| 0, SQL 2025 | none | 6,000 / 6,000 | 101 / 178 / 199 s | – | SQLN2: 6,000 |
| 1, SQL 2022 | planned move to SQLN1; SQLN1 powered off for 120 s; SQLN2 datacenter NIC disconnected for 180 s | 21,000 / 21,000 | 67 / 182 / 217 s | 44 s | SQLN1: 13,072; SQLN2: 7,928 |
| 1, SQL 2025 | same | 21,000 / 21,000 | 65 / 170 / 209 s | 42 s | SQLN1: 12,904; SQLN2: 8,096 |
| 3a, SQL 2025 | Contributor of the owner node's identity removed for 14 minutes | 18,000 / 18,000 | 61 / 189 / 229 s | – | SQLN1: 18,000 |
| 3b, SQL 2025 | both node identities without any workspace role, Arc agent and instance restarted | 9,000 / 9,000 | 70 / 151 / 188 s | 13 s | SQLN1: 9,000 |
| 2 and 7 first run, SQL 2022 | owner's storage path A off for 180 s; SAN01 off for 90 s; GW01 stopped for 300 s; both gateway members stopped (cut after 4 minutes by a capacity pause) | 14,292 seen before the pause; exact parity after the resume | 60 / 274 / 345 s | 395 s (client stopped, see test 2) | SQLN1: 14,292 |
| 2 and 7 first run, SQL 2025 | same | 16,537 seen before the pause; exact parity after the resume | 34 / 108 / 1,016 s | 395 s (same) | SQLN1: 16,537 |
| 2 and 7 rerun, SQL 2022 | SAN01 off for 90 s; both gateway members stopped for 600 s | 24,000 / 24,000 | 334 / 808 / 917 s (endpoint batches, see below) | 115 s | SQLN2: 2,502; SQLN1: 21,498 |
| 2 and 7 rerun, SQL 2025 | same | 24,000 / 24,000 | 238 / 800 / 920 s (same) | 117 s | SQLN2: 2,502; SQLN1: 21,498 |

Latency in the nested lab includes two virtualization layers and an F2 capacity shared by both mirrors, so the values compare runs with each other and don't predict production timings. In test 0 the first events include the end of the initial snapshot. In the first run of tests 2 and 7 the watchers started about 90 seconds after the workload, which inflates the latency of the first events only. The SQL Server 2025 maximum of 1,016 s in that run belongs to events committed just before the capacity pause. In the rerun, which followed the [capacity pause](#capacity-pause-during-test-7), the SQL analytics endpoint exposed new rows in batches about every five minutes, while the replication status advanced every minute, so the rerun latency measures the endpoint refresh; a 10-minute baseline without faults an hour later still showed the five-minute batches (p50 188 s and 180 s, max 343 s and 332 s, exact parity), against batches every minute before the pause. Latency measured through the endpoint after a capacity pause therefore needs a fresh baseline.

Client side, test 1 counted 17 retries and a longest write outage of 29 s on SQL Server 2022, 21 retries and 27 s on SQL Server 2025, both during the loss of the owner's network, which the cluster detects through missed heartbeats before moving the role.

## Test 1: failovers without a load balancer

The planned move, the power-off and the network loss each brought the FCI's IP online on the other node, and the gateway reconnected through the same name and port. Neither mirror reported an error or needed a reseed; the change capture caught up from the last processed position. For SQL Server 2022 this repeats the result of the [Azure VM lab](../fci/native-mirror-results.md) with the on-premises address behavior. For SQL Server 2025 it shows that the change feed keeps publishing after the instance moves to the other node and to the other node's Arc identity.

## Test 2: storage

The workload ran at 10 operations per second on each FCI in two runs. The first combined the storage faults with test 7; the rerun repeated the SAN loss after a [capacity pause](#capacity-pause-during-test-7) cut the first run short.

**Storage path.** In the first run the owner's adapter on storage switch A was disconnected for 180 s. MPIO kept the LUNs on path B, neither FCI changed state and replication continued: latency p50 during the fault was 109 s for SQL Server 2022 and 35 s for SQL Server 2025, within the range of the rest of the run.

**SAN loss.** SAN01, the iSCSI target with the disks of both FCIs, was powered off for 90 s in each run. The file share witness on DC01 kept the quorum.

| Run | Owner before | Disks or roles failed | Target back | Both FCIs online | Client write outage |
|---|---|---|---|---|---|
| First | SQLN1 | 23:14:44–47, 78 s after power-off | 23:14:56 | 23:15:31 (INST22) and 23:15:42 (INST25), on SQLN1 | not measured, client stopped |
| Rerun | SQLN2 | 00:31:32–34, 60 s after power-off | 00:32:03 | 00:32:27, on SQLN1 | 100 s on both instances; 17 and 30 retries, no lost operation |

In the first run INST22 restarted in place although it had exceeded its failover threshold, and INST25 tried SQLN2, failed there because the disks were still missing and came back online on SQLN1. In the rerun the cluster moved both roles to SQLN1, where they waited for the disks. In both runs the cluster recovered without intervention within 24–46 s of the target returning. SQL Server Agent restarted CDC capture for SQL Server 2022 and the change feed of SQL Server 2025 resumed; neither mirror reported an error or needed a reseed, `sys.dm_change_feed_errors` stayed empty during the rerun, and the rerun ended with exact parity (24,000 events on each instance).

The first workload client stopped 90 s into the SAN loss on error 596 (session in kill state), which its retry list didn't include. The list now also covers the storage and shutdown errors 596, 823, 824, 922, 926, 942, 945, 3313, 3314, 3414 and 9001 and every error of severity 20 or higher, and the client was restarted six minutes later. That restart accounts for the 395 s commit gap of the first run.

## Test 3: Fabric permissions of the node identities (SQL Server 2025)

Arc gives each node its own system-assigned managed identity, and both had Contributor on the workspace when the mirror was created.

- **3a.** The Contributor role of SQLN1, the current owner, was removed for 14 minutes under load. Replication continued without errors.
- **3b.** The role of SQLN1 was removed, the Arc agent restarted and the instance taken offline and online, so that SQL Server had to request a new token. Twelve minutes later the role of SQLN2 was also removed and the restarts repeated, leaving no node identity with any workspace role. Replication continued for the 15 minutes observed, the mirror stayed `Running` and `sys.dm_change_feed_errors` stayed empty. Both roles were then granted again.

Once the mirror exists, publishing in this lab didn't depend on the node identities' workspace roles within the observed window. The mechanism isn't documented; possible explanations are an authorization bound to the mirrored item or a cached authorization in Fabric. A longer window could behave differently, so the recommendation stays the one Microsoft gives for availability groups: grant Contributor to the identity of every node that can own the instance before going live.

## Test 7: gateway members

**One member.** In the first run the gateway service on GW01 was stopped for 300 s. The gateway cluster served the connections from GW02, both mirrors stayed `Running` without table errors, and latency p50 was 61 s for SQL Server 2022 and 34 s for SQL Server 2025. The p95 rose to 194 s and 121 s, against 70 s and 52 s in the five minutes after GW01 returned.

**Both members.** Both gateway services were stopped for 600 s in the rerun, and for the first four minutes of the same step in the first run. A sampler read the table status of both mirrors every minute.

| Mirror | During the outage | After the restart at 00:49:26 |
|---|---|---|
| SQL Server 2022 (CDC read through the gateway) | `lastSyncDateTime` froze at 00:39:03; the mirror stayed `Running` and the tables `Replicating`, with no error shown | Replication resumed at 00:50:48 and caught up the backlog in one batch of 6,907 events |
| SQL Server 2025 (change feed published by SQL Server) | `lastSyncDateTime` advanced every minute and processed rows grew by 3,605 between 00:40 and 00:45; `sys.dm_change_feed_errors` stayed empty | No change |

The first run gave the same picture through the SQL analytics endpoint: 2,079 SQL Server 2025 events committed after both gateways stopped became queryable before the outage ended, while SQL Server 2022 showed none.

For SQL Server 2022 the gateway carries the data, so the availability of the gateway cluster bounds the availability of replication, and a full gateway outage looks healthy in the mirror status. Monitor `lastSyncDateTime` against the commit rate, or the gateway members themselves. SQL Server 2025 writes the changes to the OneLake landing zone itself, and a gateway outage didn't delay them; operations that go through the connection, such as starting the mirror or adding tables, weren't tried during the outage.

## Capacity pause during test 7

During the first run a tenant automation paused the Fabric capacity at 23:37 and deallocated the Hyper-V host at 23:48, four minutes into the outage of both gateway members. The capacity was resumed and the host started at 23:52.

- All guests started automatically, the cluster brought both FCIs online on SQLN2 and the gateway members rejoined, without intervention.
- After the resume both mirrors reported `Running`, but neither replicated: `lastSyncDateTime` stayed at its value from before the pause. At 00:07 both switched to `Paused` and stayed paused until `startMirroring` was called through the REST API at 00:17. The portal equivalent is **Start replication** on the mirrored database.
- SQL Server 2022 then caught up at once. SQL Server 2025 logged error 22736 (`Error occurred while interacting with landing zone`) for 3 minutes and then caught up by itself.
- Parity was exact on both instances, without a reseed.

A production runbook that pauses the capacity has to restart mirroring after the resume and check that `lastSyncDateTime` advances again; the mirror status alone showed `Running` for 15 minutes without replication.

## SQL Server 2025 identity on an FCI

![Arc identity used after a failover](../../docs/fci-sql2025-identity.svg)

The mirroring tutorial sets the primary managed identity in the Azure portal, on the Arc resource of the SQL Server instance. Arc projects the FCI as one resource, `SQL25_INST25`, with role `FailoverClusterInstance`. On that resource the ARM update of the `authentication` property ended in `provisioningState: Failed` and the extension wrote nothing to the instance; Arc also logs that the client connection feature isn't supported for `FailoverClusterInstance`.

The configuration the extension would write was set by hand on both nodes:

1. Registry key `HKLM\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL17.INST25\MSSQLServer\FederatedAuthentication` with `ArcServerSystemAssignedManagedIdentityClientId` and `ArcServerSystemAssignedManagedIdentityTenantId` (the node's identity and tenant), `PrimaryAADTenant`, `HIMDSEndpoint` (`http://localhost:40342/metadata/identity/oauth2/token`), `HIMDSApiVersion` (`2020-06-01`) and the standard Entra endpoint values.
2. Read access for the SQL Server service account and the service SID (`NT Service\MSSQL$INST25`) on the Arc agent's `Tokens` folder, and membership of both in the local group `Hybrid agent extension applications`.
3. Restart of the SQL Server role.

After that, `sys.dm_server_managed_identities` returned one row and the mirror created with source type `SqlServer2025` replicated.

The cluster then changed the picture. The SQL Server resource checkpoints the key `MSSQL17.INST25\MSSQLServer`, including `FederatedAuthentication`, and restores it on the new owner at every failover. After a move from SQLN2 to SQLN1 both nodes held SQLN2's client ID, and the DMV on SQLN1 reported it. The Arc agent on SQLN1 returns 404 when asked for SQLN2's client ID and SQLN1's identity when asked without one. Mirroring kept working on SQLN1. The Arc agent on SQLN1 can't issue a token for SQLN2's identity, so SQL Server must request the token without the client ID and publish as the current node. In this lab the DMV value had no effect on mirroring and didn't show the identity in use.

Consequences for an on-premises SQL Server 2025 FCI:

- Plan the identity configuration as a manual or scripted step on each node until Arc supports it on FCIs; Microsoft lists Entra authentication as [unsupported](https://learn.microsoft.com/en-us/sql/sql-server/azure-arc/managed-identity) with FCIs.
- Grant Contributor on the workspace to every node identity.
- Don't rely on `sys.dm_server_managed_identities` to tell which node identity is in use.

## What the lab built differently from the design

| Design | Built | Effect |
|---|---|---|
| gMSAs for the SQL Server services | Domain user accounts `svc-sql22`, `svc-sql25` | None on mirroring; gMSAs remain to test with the customer's configuration |
| SQL Server Browser off | Browser on | Required: the cluster resource of a named FCI connects to `<network name>\<instance>` |
| Security baseline GPO, forced encryption | Encrypted connection with the domain CA certificate, validated by the gateway; no baseline GPO, encryption not forced on the server | Test 5 is covered for the certificate chain only |
| Latest CU | RTM for both versions | Test 4 (rolling CU upgrade) not run |
| `sa` owns the CDC jobs | `sa` disabled on SQL Server 2025, which has no CDC jobs; SQL Server 2022 unchanged | None |

## Not run

- **Test 4, rolling CU upgrade.** Both instances are RTM. The upgrade remains for the [pilot](../fci/on-premises-validation.md#pilot-on-the-customers-pre-production-fci), where the customer's patch process applies.
- **Test 5, baseline GPO and forced encryption.** Covered only for the certificate path described above.
- **Test 6, DDL release and long transactions.** The [on-premises validation](../fci/on-premises-validation.md) runs them on a database shaped like the customer's.

## Evidence

The watcher CSVs (`<label>-events.csv`, `<label>-status.csv`), the Run Command outputs and the parity results are kept under `private\nested-fmnst` and are not published, because they contain tenant and subscription identifiers.
