# Availability group of two FCIs, mirrored from the secondary

This scenario extends the [nested lab](README.md) with a topology that some on-premises sites run: an Always On availability group whose primary and secondary replicas are each a failover cluster instance. The test question is whether Fabric can take CDC from the secondary side, so that the mirroring load stays off the primary, and what happens to each mirroring path when nodes, instances or the AG fail over.

Three paths ran side by side on the same database:

1. **Native mirroring through the AG listener.** The gateway connects to `AGL22`, which always points to the primary.
2. **Native mirroring pointed at the secondary.** The gateway connects directly to the network name of the secondary FCI, `SQL22B`, and reads the CDC change tables that the AG redo writes there.
3. **Open Mirroring with the [CDC publisher](../fci/publisher-rs/README.md).** The publisher connects to `AGL22` with `ApplicationIntent=ReadOnly`, so read-only routing sends it to the secondary, and it writes Parquet batches to the landing zone with the Arc identity of the gateway member that runs it.

![AG22 with two FCI replicas on a four-node cluster, the AGL22 listener, the gateway cluster, the CDC publisher and three Fabric items](../../docs/ag-fci-nested.svg)

The setup of path 2, its obstacles and solutions, and the internal path of a change from the primary to Fabric, with the time of each hop, are in [native mirroring from an AG secondary](../../docs/native-mirroring-from-ag-secondary.md).

## Topology

| Component | Configuration |
|---|---|
| Cluster | `SQLCLU` with four nodes (SQLN1 to SQLN4) on one subnet, file share witness on DC01 |
| Primary replica | FCI `SQL22\INST22`, 192.168.50.41, port 14331, nodes SQLN1 and SQLN2, iSCSI target `fci` |
| Secondary replica | FCI `SQL22B\INST22B`, 192.168.50.43, port 14333, nodes SQLN3 and SQLN4, iSCSI target `fcib` |
| AG | `AG22`, database `AgFciLab`, synchronous commit, manual failover (automatic failover isn't available when a replica is an FCI), manual seeding through `\\SAN01\AgSeed` |
| Readable secondary | `ALLOW_CONNECTIONS = ALL` on both roles; each replica routes read-only sessions to the other |
| Listener | `AGL22`, 192.168.50.44, port 14334, certificate from the domain CA |
| CDC jobs | Capture and cleanup jobs in `msdb` on both instances; the job `AG22 CDC role guard` runs every 10 s on both and keeps them enabled only where the replica is primary |
| Gateway | Cluster GW01 and GW02, encrypted connections with certificate validation |
| Publisher | GW02, SYSTEM scheduled task `CdcPublisher`, `server = "AGL22.onprem.test,14334"`, `application_intent = "ReadOnly"`, `auth = "arc"` |

Each FCI must run only on its own two nodes, and the two FCIs never share a node: SQL Server doesn't support two replicas of the same AG on one node, and a node joined later becomes a possible owner of every existing resource. The `owners` step restricts the possible owners of every resource in each SQL Server group.

## Build

The guests SQLN3 and SQLN4, the second iSCSI target and the cluster join reuse the regular phases; the `Ag` phase then builds the AG. Run from the repository root with Azure CLI signed in.

```powershell
foreach ($p in 'Guests','Join','San','Cluster') { .\labs\nested\Invoke-NestedHost.ps1 -Phase $p }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Sql -Data @{ instance = '22B' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Configure -Data @{ instance = '22B' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Ag -Data @{ steps = 'owners,hadr,endpoints,database,create,seed,listener,cdcjobs' } -TimeoutMinutes 90
.\labs\nested\Invoke-NestedHost.ps1 -Phase Ag -Data @{ steps = 'failover:22B,cdcjobs,failover:22,status' }
```

| Ag step | What it does |
|---|---|
| `owners` | Possible owners of each SQL Server group and its resources limited to the nodes where that instance is installed |
| `hadr` | Always On enabled through the SQL Server WMI provider (`HADRServiceSettings.ChangeHADRService`) on the owner node, then an FCI restart |
| `endpoints` | `Hadr_endpoint` on port 5022 bound to the FCI address, Windows authentication, AES; `CONNECT` for the service account; firewall for 5022 and the listener port |
| `database` | `AgFciLab` on the primary from [source22.sql](source22.sql) with CDC on `dbo.Orders` and `dbo.LoadEvents`; the Fabric SQL login created on both instances with the same SID; `ONPREM\GW02$` as reader for the publisher; the seed share |
| `create` | Full backup, `CREATE AVAILABILITY GROUP` with both replicas, log backup |
| `seed` | Join on the secondary, restore with `NORECOVERY`, `SET HADR`, wait for `SYNCHRONIZED` |
| `listener` | `AGL22` with a static address |
| `cdcjobs` | Capture (polling interval 1 s) and cleanup jobs on the current primary, and the role guard job on both instances |
| `failover:<22\|22B>` | Planned failover to the named replica, wait until both copies are `SYNCHRONIZED` |
| `reseed` | Rebuilds the secondary copy from new backups of the primary (see [Reseed](#reseed-the-secondary-copy)) |
| `status` | Role, owner node, synchronization state, queues and CDC job state of each replica |

`sp_cdc_add_job` needs a writable database, so the capture and cleanup jobs are created on each instance while it is primary; the second `Ag` call does that for `SQL22B`. The jobs live in `msdb`, which the AG doesn't replicate.

### Mirrors and publisher

```powershell
.\labs\nested\New-NestedMirror.ps1 -Instance 22 -Database AgFciLab -Server 'AGL22.onprem.test,14334' -Tag AgListener -DisplayName AgFciNativeListener
.\labs\nested\New-NestedMirror.ps1 -Instance 22 -Database AgFciLab -Server 'SQL22B.onprem.test,14333' -Tag AgSecondary -DisplayName AgFciNativeSecondary
.\labs\nested\Invoke-NestedHost.ps1 -Phase Arc -Data @{ only = 'GW02' } -Secret @{ armToken = '<token>' }
.\labs\nested\New-NestedPublisher.ps1
```

`New-NestedMirror.ps1 -Server` creates the gateway connection to the listener or to a replica instead of the FCI network name. [New-NestedPublisher.ps1](New-NestedPublisher.ps1) creates the Open Mirroring item, gives the Arc system-assigned identity of GW02 the Contributor role on the workspace, writes `publisher.toml` and installs the publisher through the `Publisher` phase (`action = install | restart | stop | logs`).

## Results

The workload ran on DC01 through `AGL22` with `ApplicationIntent=ReadWrite`, so it always wrote to the primary. Each operation is one transaction on `dbo.Orders` and `dbo.LoadEvents`; the watcher reads `LoadEvents` through the SQL analytics endpoint of each Fabric item and measures the time from commit to visibility.

### Baseline, 10 operations/s for 10 minutes

| Path | Events | Latency p50 / p95 / max | Parity |
|---|---|---|---|
| 1 Native, listener (reads the primary) | 6,004 of 6,004 | 55 s / 107 s / 124 s | Exact |
| 2 Native, `SQL22B` direct (reads the secondary) | 6,004 of 6,004 | 53 s / 109 s / 138 s | Exact |

Native mirroring pointed at a readable secondary worked with the same latency as the path through the listener. The gateway opens a short connection to the source about every 30 s and reads the change tables, which on the secondary the AG redo keeps current.

### Fault run, 10 operations/s for 40 minutes

| Time (UTC) | Fault | Effect |
|---|---|---|
| 22:02 | **A** Planned move of `INST22B` from SQLN3 to SQLN4 | The move completed in 22 s. On restart the secondary copy of `AgFciLab` failed recovery with error 9004 (log corrupt) and stayed `NOT SYNCHRONIZING`. |
| 22:10 | **B** Power off SQLN1, owner of `INST22` (and `INST25`), for 60 s | `INST22` came online on SQLN2 at 22:10:50. The secondary copy failed recovery again with 9004. |
| 22:17 | AG failover to `SQL22B` | Not run: two lab phases on DC01 overwrote each other's scheduled task (fixed). It ran later under stress, see **C**. |

| Path | Events | Latency p50 / p95 / max | Parity |
|---|---|---|---|
| 1 Native, listener | 24,004 of 24,004 | 55 s / 470 s / 590 s | Exact |
| 2 Native, `SQL22B` direct | 162 (stopped at the first fault) | – | Caught up after the reseed and the AG failover |
| 3 Publisher | 24,004 of 24,004 | 32 s / 521 s / 641 s | Exact |

From 22:03 to about 22:12 no path delivered anything: the events committed in that window landed in Fabric only after 22:13, on both the listener path and the publisher. CDC capture on the primary stopped when the synchronous secondary copy failed, and resumed only after the primary FCI restarted on SQLN2. This matches the behavior described in [AG and FCI compared](../../docs/ag-vs-fci.md#cdc-capture-waits-for-every-synchronous-secondary): the capture job reads only log records that every synchronous secondary has hardened. In this run the restart of the primary cleared the condition; a secondary that stays `NOT SYNCHRONIZING` without that restart was not tested.

The status of mirror 2 stayed `Running` with both tables `Replicating` throughout, while its data stopped at the first fault.

The publisher session broke at 22:03. Read-only routing has no healthy secondary database to offer, so the listener connected the publisher to the primary, where it continued (`lock.acquired node=SQLN1`, then `node=SQLN2` after fault B). While it read the primary its latency averaged about 24 s, against about 47 s for mirror 1 in the same minutes. After a restart at 22:59 it acquired the lock on SQLN4, the secondary again.

The secondary copy was rebuilt with the `reseed` step at 22:53, with the primary online. The workload completed every operation; the longest gap between commits, 50 s, was the primary FCI restart.

### Stress with an AG failover, 40 operations/s for 20 minutes

| Time (UTC) | Event |
|---|---|
| 23:01 | Workload starts; AG `SYNCHRONIZED`, primary `SQL22` on SQLN2, secondary `SQL22B` on SQLN4; publisher on SQLN4 |
| 23:06–23:13 | Checks every 5 minutes: redo queue about 200 KB, CDC scan age 0–1 s, publisher batches of about 85–130 rows every 2 s, 0.3–3.6 s from commit to landing zone |
| 23:15:58 | **C** `ALTER AVAILABILITY GROUP AG22 FAILOVER` on `SQL22B`; both copies `SYNCHRONIZED` again at 23:16:21; the guard job moved the CDC jobs to `SQL22B` |
| 23:16:06 | The publisher reconnected through `AGL22` to SQLN4 while the role change was in progress, and kept that session after `SQL22B` became primary |
| 23:23:28 | Publisher restart: read-only routing sent it to SQLN2, the new secondary |

| Path | Events | Latency p50 / p95 / max | Parity |
|---|---|---|---|
| 1 Native, listener | 48,004 of 48,004 | 48 s / 74 s / 118 s | Exact |
| 3 Publisher | 48,004 of 48,004 | 33 s / 57 s / 117 s | Exact |
| 2 Native, `SQL22B` direct | 71,846 (backlog since the first fault, then the stress) | – | Exact at the end |

The workload completed 48,004 operations with 3 retries and a longest client outage of 4.4 s during the AG failover. The publisher latency before, during and after the failover stayed at p50 32–34 s; the native listener path at 44–61 s.

Mirror 2 delivered nothing between the reseed and 23:21:48, five minutes after `SQL22B` became primary; then it replayed the whole backlog and ended with exact parity on `Orders` (19,504 rows) and `LoadEvents` (78,012 rows). Its status never left `Running`.

### Failback and a second secondary FCI move, 10 operations/s for 20 minutes

Before this run the host had been deallocated and started again, which brought `INST22B` online on SQLN3. The secondary copy came back `SYNCHRONIZED` without errors. The two native mirrors were `Paused` after the capacity pause and were resumed with `startMirroring`.

| Time (UTC) | Event |
|---|---|
| 00:21:08 | `failover:22`: `SQL22` primary on SQLN2, `SQL22B` secondary on SQLN3; both copies `SYNCHRONIZED` at 00:21:18 |
| 00:22:58 | Publisher restart: read-only routing sent it to SQLN3, the secondary |
| 00:27:09 | Workload starts |
| 00:27:41 | One transient connection error on the publisher; it reconnected to SQLN3 |
| 00:33:43 | **D** Planned move of `INST22B` from SQLN3 to SQLN4; online on SQLN4 at 00:34:40 |
| 00:34:41 | The publisher lost its session and read-only routing sent it to the primary, SQLN2 |
| 00:36:57 | Secondary copy `SYNCHRONIZED`, redo queue 20 KB, CDC scan age 1 s |

| Path | Events | Latency p50 / p95 / max | Parity |
|---|---|---|---|
| 1 Native, listener | 12,004 of 12,004 | 52 s / 72 s / 85 s | Exact |
| 2 Native, `SQL22B` direct | 12,004 of 12,004 | 48 s / 83 s / 143 s | Exact |
| 3 Publisher | 12,004 of 12,004 | 32 s / 54 s / 86 s | Exact |

The workload completed 12,004 operations with no retries and no client outage: the move of the secondary FCI does not affect commits on the primary. Error 9004 did not reproduce, either after the move or after the host restart.

Latency p50 by window (before the move, the 3 minutes from the move, after):

| Path | Before | Move | After |
|---|---|---|---|
| 1 Native, listener | 47 s | 50 s | 55 s |
| 2 Native, `SQL22B` direct | 39 s | 61 s | 50 s |
| 3 Publisher | 34 s | 33 s | 30 s |

Mirror 2 replicated from `SQL22B` as a secondary for the whole run; during the move its maximum latency rose to 143 s and it caught up without intervention.

### Change path, per hop, and a `READ_ONLY` secondary

After a cold stop of the host, both native mirrors came back `Running` with `lastSyncDateTime` frozen and no error; `stopMirroring` followed by `startMirroring` resumed them. A probe on DC01 then committed single changes and timed, with one stopwatch, when each became visible: commit p50 7–8 ms, row readable on `SQL22B` p50 55–180 ms, CDC row on the primary p50 0.8 s, CDC row on `SQL22B` 1.05–1.25 s. `sys.dm_cdc_log_scan_sessions` listed scans on the primary only. In the run that followed (1,500 changes at 5 per second) the mirror reading the secondary had p50 56 s, p95 81 s, max 96 s, and the mirror through the listener p50 42 s, p95 74 s, max 88 s, both with exact parity.

With the workload running, `SQL22B` was switched to `SECONDARY_ROLE (ALLOW_CONNECTIONS = READ_ONLY)`. A connection without `ApplicationIntent=ReadOnly` gets error 978, and the gateway connection has no such setting: mirror 2 stopped delivering while its status stayed `Running` and its tables `Replicating` with no error. Ten minutes later the option was set back to `ALL` and the mirror caught up by itself in about 3 minutes, with exact parity.

[Native mirroring from an AG secondary](../../docs/native-mirroring-from-ag-secondary.md) describes each hop and the statements the replicator runs, captured with Extended Events.
## Findings

- **CDC from a secondary FCI works with both native mirroring and the publisher.** The change tables on the secondary are a replica of those on the primary, so the source of the changes is still the capture job on the primary; reading on the secondary moves only the read load.
- **Monitor freshness, not status.** A mirror pointed at a secondary whose database fails, or that allows only read-intent connections, keeps the status `Running` and `Replicating` and delivers nothing; so did both mirrors after a cold stop of the host, until `stopMirroring` and `startMirroring`. After the reseed, mirror 2 stayed silent until the next AG failover; in the failback run it followed the secondary normally, including through a move of the secondary FCI. Compare the latest change visible in Fabric with the source, for example a heartbeat row.
- **A failed synchronous secondary stops CDC on the primary.** With the secondary copy `NOT SYNCHRONIZING`, capture on the primary stopped for about 10 minutes, and every path stopped with it. Remove a failed synchronous replica from the AG, or switch it to asynchronous commit, until it is reseeded. A secondary that comes back within a minute, as in move D, causes no measurable delay.
- **Read-only routing falls back to the primary.** While the secondary database was unusable, and during move D, the publisher's read-only session landed on the primary and kept publishing. After an AG failover a session that survives the role change stays on the new primary. In both cases the publisher returns to a secondary only when it reconnects.
- **The publisher's single-writer lock works on a secondary.** `sp_getapplock` with a session owner is allowed on a readable secondary, and the lock moved with the session on every reconnect.
- **The secondary FCI move corrupted the secondary copy once.** Error 9004 appeared after the first planned move of `INST22B` and again when the primary failed over. It did not reproduce on the second move (D) or after a host restart that moved `INST22B` between nodes. The cluster disks had the expected owners, so the cause is probably the nested storage path (iSCSI target on a Hyper-V guest, write caching) rather than SQL Server; it was not tested on physical storage.

## Reseed the secondary copy

A secondary copy that fails recovery can't run `ALTER DATABASE ... SET HADR OFF`, because that statement recovers the database first. The `reseed` step works from the primary, which stays online:

1. `ALTER AVAILABILITY GROUP AG22 REMOVE DATABASE AgFciLab` on the primary. The secondary copy goes to `RESTORING`.
2. `DROP DATABASE AgFciLab` on the secondary.
3. Full and log backup on the primary, `ALTER AVAILABILITY GROUP AG22 ADD DATABASE AgFciLab`.
4. Restore both backups `WITH NORECOVERY` on the secondary, `ALTER DATABASE AgFciLab SET HADR AVAILABILITY GROUP = AG22`.
5. Wait for `SYNCHRONIZED`.

CDC metadata travels with the database, so the change tables on the secondary are back after the restore. The Fabric mirrors keep their position: mirror 1 and the publisher read the primary in the meantime, and mirror 2 replayed from its last LSN.

## Build quirks

| Symptom | Cause and fix |
|---|---|
| `CREATE AVAILABILITY GROUP` fails with error 35222 although `SERVERPROPERTY('IsHadrEnabled')` returns 1 | `HADR_Enabled` was set in the registry. Enable Always On through the SQL Server WMI provider (`ChangeHADRService`, as Configuration Manager does) and restart the FCI. |
| An FCI may fail over to a node of the other FCI | Nodes joined later become possible owners of every resource. The `owners` step limits each group to its own nodes. |
| A lab phase on DC01 reports "no output" while the work ran | Two phases used the same scheduled task name on DC01. Each guest task now has its own name and folder. |
| The publisher logs `capture.stalled role=secondary` with a lag of 120–150 s while the source is idle | The probe compares `last_commit_time` of the secondary copy with the newest `tran_end_time` in `cdc.lsn_time_mapping`. Probably commits that change no tracked table advance the first and not the second. Data isn't affected. |
