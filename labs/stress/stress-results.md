# Stress test results

These runs push the AG and FCI labs with a heavy, continuous write load on the smallest instances and inject planned failovers, repeated failovers and the abrupt loss of the primary VM. The method, the workload and the fairness caveats are in the [stress test README](README.md).

## Summary

- Both topologies kept the Fabric mirror `Running` through every scenario, without reseed, and every run ended with exact parity between SQL Server and Fabric (row counts, ID sums and amount sums).
- Under load the source keeps up and Fabric sets the freshness. At about 200 transactions per second (9,000 row changes per second) on clean change tables, `LoadEvents` rows reach the SQL analytics endpoint after about 2.5 minutes at the median and 4.5 minutes at the 95th percentile. `Orders`, which carries 98% of the changes, lands in batches of about 180,000 rows every 3–4 minutes, falls behind during the load and catches up 9–12 minutes after it ends.
- The CDC change tables are the hidden limit. With the default three-day retention they grew to 60–81 million rows; Fabric's extraction reads them by key, and once they no longer fitted in memory the FCI shared disk, which has neither host caching nor bursting, saturated at 1,100 IOPS and commits stalled. Cleaning the change tables restored the throughput and halved the freshness latency.
- After a failover, client writes resume in 23–64 seconds on both topologies; on clean change tables the AG `FAILOVER` command takes 5 seconds.
- On the Fabric side an AG failover costs more. After an FCI move, batches resumed within 8 minutes and kept landing between three moves 3 minutes apart. After an AG failover, Fabric landed nothing for up to 21 minutes, and with three failovers nothing landed until the load ended.
- When the primary VM is lost, CDC capture on the FCI is back within about two minutes. On the AG, capture stops until the lost synchronous replica returns, the log cannot be truncated, and the catch-up afterwards slows both the source and Fabric: the last orders of that run reached Fabric 53 minutes after the load ended.
- Each VNet data gateway member consumes 4 CU. Three members improved the median latency by about 30 seconds and drove the F2 capacity into rejection within 15 minutes.
- The Rust CDC publisher of the FCI lab ran the same FCI scenarios through Open Mirroring; the [comparison](../fci/publisher-results.md#fault-scenarios-under-stress-compared-with-native-mirroring) shows `LoadEvents` p95 of 98–190 seconds and no `Orders` drain after the load.

## Environment

| Item | Value |
|---|---|
| SQL Server | 2022 Developer, `Standard_D2s_v5` (2 vCPU, 8 GiB) on every node |
| Storage | Premium SSD P15 for the database files; FCI on a shared disk, AG replicas on their OS disks |
| Recovery | Full recovery model, log backup every minute |
| Fabric | F2 capacity, one VNet data gateway shared by both mirrors, one member |
| Load | 4 streams paced to 250 transactions per second in total, 20 rows per transaction, 15 minutes per run |
| Fabric watcher | `LoadEvents` latency for every transaction, `Orders` latency for every 100th batch, final parity |

### Calibration

Closed-loop steps of 90 seconds, without pacing, on each topology with mirroring active:

| Streams | FCI transactions/s | AG transactions/s |
|---:|---:|---:|
| 1 | 263 | 241 |
| 2 | 362 | 340 |
| 4 | 226 | 447 |
| 8 | 818, in bursts; CDC capture lag up to 53 s | 507 |

The FCI step with 4 streams fell during a log-backup and checkpoint cycle, and the 8-stream step ran in bursts. The paced rate of 250 transactions per second sits at about 70% of the steadier AG figures and below every FCI step except the dip. With mirroring, log backups and CDC capture running, the achieved rate was 140–213 transactions per second; the source was not saturated outside the failover windows (CPU averaged 31–41%, CDC capture lag stayed below 10 s).

## Sustained load

| Run | Transactions/s | Commit p95 | Log write | Sync commit | `LoadEvents` to endpoint p50 / p95 / max | OneLake landing p50 | Fabric batches | Longest gap between batches |
|---|---:|---:|---:|---:|---|---:|---:|---:|
| FCI, first run | 213 | 30 ms | 7 ms | – | 145 / 297 / – s | 111 s | 10 | – |
| FCI, second run | 181 | 48 ms | 13 ms | – | 340 / 685 / 731 s | 228 s | 6 | 326 s |
| FCI, third run, cleaned change tables | 201 | 33 ms | 7.7 ms | – | 160 / 270 / 300 s | 121 s | 10 | 197 s |
| AG, first valid run | 172 | 52 ms | 23 ms | 6.9 ms | 355 / 703 / 741 s | 339 s | 4 | 680 s |
| AG, second valid run | 188 | 43 ms | 9.6 ms | 6.8 ms | 345 / 693 / 764 s | 339 s | 3 | 663 s |

- Fabric applies the changes in batches. With a high change rate each batch is large, so the interval between batches grows and the start of the next batch sets the freshness.
- The first FCI run started on empty tables and was the fastest. Later runs started on tables that previous runs had already filled, and the third FCI run, after the change tables were cleaned, came back close to the first; see [Freshness and table size](#freshness-and-table-size) and [Cleaning the change tables](#cleaning-the-change-tables).
- The FCI landed more, smaller batches and showed a longer delay between OneLake landing and endpoint visibility (p50 122 s against 4–16 s on the AG). End to end the two topologies were within 15 seconds of each other at the median.
- The AG pays about 7 ms per commit to harden the log on the synchronous secondary (`HADR_SYNC_COMMIT`). At this load the cost stayed inside the commit p95.

## Planned failover

The fault started at minute 5 of the 15-minute load: an FCI `Move` to the other node, or an AG `FAILOVER` to the synchronous secondary.

| Measure | FCI | AG |
|---|---|---|
| Longest client outage | 53.8 s | 46.1 s |
| Retries (all succeeded, no duplicates) | 288 | 286 |
| Transactions/s over the run | 143 | 140 |
| Peak CDC capture lag | 54 s | 4 s |
| `LoadEvents` to endpoint p50 / p95 / max | 365 / 596 / 638 s | 371 / 1,153 / 1,390 s |
| Longest gap between Fabric batches | 473 s | 1,281 s |
| Orders drain after the load ended | 14 min | 28 min |

Under load both failovers took far longer than in the idle lab (14 s and 9 s). The FCI must stop the instance, move the disk and run crash recovery on a log under heavy write; the AG `FAILOVER` command itself took 24.6 s and the listener answered on the new primary after 30.9 s. On the AG, throughput stayed reduced for about three minutes after the failover, while the new secondary caught up.

On the FCI, capture lag peaked at 54 s because SQL Server Agent starts the capture job only after the instance is online. On the AG the guard job had already started capture on the new primary. Fabric still saw the longer interruption on the AG: one gap between batches lasted more than 21 minutes.

## Primary VM lost

The orchestrator powered off the VM that owned the instance or the primary replica, without a guest shutdown, and started it again after 5 minutes. The FCI case ran twice in sequence, losing each node once, so the second FCI run carried 30 minutes of load with two node losses 19 minutes apart.

![Throughput, CDC capture lag and log use during the node-loss runs](../../docs/stress-node-loss.svg)

| Measure | FCI (second loss) | AG |
|---|---|---|
| Longest client outage | 64 s | 46 s |
| Transactions/s over the run | 147 | 162 |
| Peak CDC capture lag | 86 s | 336 s |
| Peak log use | 41% | 100%, log autogrew from 1,608 to 1,800 MB |
| Log write / sync commit average | 25 ms / – | 34 ms / 14.3 ms |
| `LoadEvents` to endpoint p50 / p95 / max | 414 / 735 / 803 s | 446 / 1,139 / 1,183 s |
| Orders drain after the load ended | about 30 min (two runs of load) | 53 min |
| Manual steps | None | None in this run; the replica came back after 5 minutes |

**FCI.** The surviving node took ownership after about 50–64 seconds, ran recovery and SQL Server Agent restarted the capture job. Capture lag fell from 86 s to about 1 s within two minutes. Writes, capture and the mirror carried on as in the sustained runs.

**AG.** Client writes resumed on the surviving replica after 46 seconds, at about 200 transactions per second. CDC capture, however, waited for the powered-off synchronous replica (see [CDC capture waits for every synchronous secondary](../../docs/ag-vs-fci.md#cdc-capture-waits-for-every-synchronous-secondary)):

1. While the replica was down, capture lag grew by 30 seconds every 30 seconds, up to 336 s, and no new changes reached Fabric.
2. The log could not be truncated (`log_reuse_wait_desc` = `AVAILABILITY_REPLICA`). Log use grew from 32% to 69% during the outage and kept growing during the catch-up, until it reached 100% and the log autogrew.
3. When the replica returned, the primary had 288 MB to send and the secondary 399 MB to redo. Capture lag fell to about 2 minutes and stayed there until the end of the load. SQL Server I/O averaged 1,772 IOPS over the run with a peak of 9,400, against 682 and 1,112 on the FCI, and sync commit averaged 14 ms.
4. Throughput fell to 30–75 transactions per second for about a minute twice: once during the outage and once during the catch-up, while log use was at 100%.
5. Changes committed during the outage reached Fabric only after the replica returned; changes committed from then on took 16–19 minutes.

A longer outage would grow the log further, up to the size of the log disk. In production this calls for the `Relax` runbook (switch the lost replica to asynchronous commit) or an alert on `log_reuse_wait_desc` well before the disk fills.

## Repeated failovers

The repeated scenario moves the instance or fails over the primary three times, at minutes 5, 8 and 11 of the load.

### First FCI attempt: the shared disk saturated before any fault

The first FCI run was discarded. About one minute into the load, before the first `Move`, throughput collapsed from about 200 to 1–12 transactions per second, and log writes averaged 1.7 seconds. CPU stayed low. Azure Monitor showed about 1,090 read IOPS on the owner node for five minutes, which is the 1,100 IOPS limit of the P15 shared disk. The load client stopped after 354 seconds on a network error that its retry logic did not classify as transient; the client now inspects inner exceptions and retries this case. The mirror stayed `Running` and reached exact parity after the drain.

The cause was the size of the CDC change tables; see [Change tables and the FCI shared disk](#change-tables-and-the-fci-shared-disk). Both labs were cleaned to the last 60 minutes of changes before the repeated scenario was run again.

### Repeated failovers on clean change tables

| Measure | FCI, three `Move`s | AG, three `FAILOVER`s |
|---|---|---|
| Transactions/s over the run | 177 | 202 |
| Longest client outage | 28.3 s | 23.1 s |
| Retries (all succeeded, no duplicates) | 253 | 246 |
| Failover command | – | 5.0–5.1 s each; listener on the new primary after 5–19 s |
| Peak CDC capture lag | 29 s | 22 s |
| Peak log use | 30% | 30% |
| SQL Server IOPS average / peak | 475 / 1,089 | 492 / 1,689 |
| `LoadEvents` batches landed during the load | 6 | 0 |
| `LoadEvents` to endpoint p50 / p95 / max | 255 / 488 / 526 s | 1,169 / 1,556 / 1,595 s |
| `Orders` probe to endpoint p50 / p95 / max | 1,091 / 1,465 / 1,502 s | 1,180 / 1,566 / 1,606 s |
| `Orders` drain after the load ended | 11.2 min | 12.1 min |
| Mirror state, reseed, final parity | `Running`, no reseed, exact | `Running`, no reseed, exact |

With the change tables cleaned, both sources absorbed three failovers in six minutes without strain. The AG `FAILOVER` command took 5 seconds, against 24.6 seconds in the planned run on full change tables, and the FCI outage fell from 54 to 28 seconds. CDC capture lag stayed below 30 seconds on both, and the log never exceeded 30%.

The difference is on the Fabric side. On the FCI, `LoadEvents` kept landing between the moves, six batches during the load. On the AG, no batch of either table landed during the load: the first `Orders` batch arrived 5 minutes after the load ended and `LoadEvents` followed the `Orders` drain, 26 minutes after the start. The planned AG run showed the same pattern on a smaller scale, with a gap of 21 minutes between batches after a single failover, against 8 minutes on the FCI. The source had the changes captured within seconds in every case, so the delay comes from the mirror's restart after an AG failover. The runs do not show which step of the restart takes the time. With failovers 3 minutes apart, the observed pattern fits a restart that each failover interrupted before it completed.
## Gateway scaling

The VNet data gateway was scaled from one to three members and the sustained FCI run was repeated, on clean change tables in both cases. Fabric throttled the capacity 10 minutes into the three-member run, so the comparison uses the transactions committed in the first 9 minutes of each run.

| Measure, first 9 minutes | One member | Three members |
|---|---:|---:|
| `LoadEvents` to endpoint p50 / p95 / max | 133 / 250 / 284 s | 104 / 238 / 260 s |
| Interval between `Orders` batches | about 4 min | about 3 min |
| `Orders` rows per batch | about 180,000 | about 176,000 |
| SQL Server IOPS average over the run | 474 | 639 |
| Gateway capacity consumption | 4 CU | 12 CU |

More members shortened the median by about 30 seconds and made `Orders` batches more frequent, while the batch size stayed the same. The source worked harder during the same run: IOPS rose by a third, log writes averaged 136 ms against 8 ms, and throughput fell from 201 to 157 transactions per second.

A VNet data gateway consumes a fixed 4 CU per member ([VNet data gateway capacity consumption](https://learn.microsoft.com/data-integration/vnet/data-gateway-business-model)), against the 2 CU of an F2. One member already exceeds an F2, and background consumption is smoothed over 24 hours. With three members the capacity reached background rejection: from 10 minutes into the run, the SQL analytics endpoint and the mirroring REST API answered `CapacityLimitExceeded`. Rejection lasted at least 37 minutes, including 5 minutes after the gateway was reduced to one member. The capacity was paused and resumed, which clears the accumulated overage. Three minutes later both mirrors were `Running` and the source and Fabric matched exactly; since a drain takes 9–12 minutes, most of the run had landed during the throttling. The gateway was returned to one member.

## Freshness and table size

The time from the end of the load until the last `Orders` probe was visible in Fabric grew from run to run, and fell once the CDC change tables were cleaned ([Cleaning the change tables](#cleaning-the-change-tables)):

| Topology | Run | Change tables | Orders drain after the load ended |
|---|---|---|---:|
| FCI | second sustained | growing | 13 min |
| FCI | planned | growing | 14 min |
| FCI | two node losses, 30 minutes of load | growing | about 30 min |
| FCI | three moves | cleaned | 11.2 min |
| FCI | sustained | cleaned | 9.4 min |
| AG | first valid sustained | growing | 15 min |
| AG | second valid sustained | growing | 21 min |
| AG | planned | growing | 28 min |
| AG | primary lost | growing | 53 min |
| AG | three failovers | cleaned | 12.1 min |

`Orders` carries about 98% of the change volume. During the load Fabric applied it in batches of about 180,000 rows, at most one every 4 minutes: 0–3 batches per 15-minute load, while the source produced about 9,000 row changes per second. After the load the batches grew to about 725,000 rows per minute. For `Orders`, freshness under this load therefore comes mostly from the drain. The AG tables were larger because the AG ran more load in total:

| Source after the runs | FCI | AG |
|---|---:|---:|
| `Orders` rows | 13.7 million | 18.5 million |
| `Orders` data size | 824 MB | 1,113 MB |
| Rows in the CDC change tables | 60.1 million | 81.2 million |
| CDC retention | 4,320 min (3 days, default) | 4,320 min |

With the default retention the change tables keep every change of the last three days, and under this load they already held more than four times as many rows as `Orders`. The next section shows how this volume turns into random reads on the source.

## Change tables and the FCI shared disk

Fabric reads the changes through CDC with net changes enabled (`supports_net_changes = 1`, a prerequisite of SQL Server mirroring). CDC then keeps a second index on each change table, keyed on the primary key of the source table, and the Diagnose counters show the extraction reading it through range scans.

After the aborted FCI run the instance had restarted with a cold buffer pool, and the only activity was Fabric draining the backlog. In that window the Diagnose phase recorded:

| Measure | Value |
|---|---:|
| Reads on the `FciMirrorLab` data file | 412,000 (13.3 GB) |
| Range scans on the net-changes index of `cdc.dbo_Orders_CT` | 928,000 |
| Page I/O waits on that index | 201,000 |
| tempdb reads and writes | about 1.8 GB |
| SQL Server memory | about 5.6 GB of 8 GiB |

Almost every read went to the net-changes index of the `Orders` change table. With 60 million change rows the index no longer fitted in the buffer pool, so each extraction read pages from disk, and on the FCI those reads shared the 1,100 IOPS of the P15 disk with the log writes of the load.

The two topologies differ in the storage that absorbs these reads. Azure shared disks support neither host caching nor disk bursting on Premium SSD ([shared disk limitations](https://learn.microsoft.com/azure/virtual-machines/disks-shared#premium-ssd)). Every miss therefore lands on the disk limit: in the node-loss runs the FCI peaked at 1,112 IOPS, while the AG, whose replicas keep the database on their own Premium SSD with read/write host caching, reached 9,400 IOPS during the catch-up after the primary was lost.

### Cleaning the change tables

[`cdc-cleanup.sql`](cdc-cleanup.sql), run through the `CdcCleanup` guest phase, removes the change rows older than a given number of minutes with `sys.sp_cdc_cleanup_change_table`, in batches of 20,000 rows that commit on their own. It was run only after exact parity, because rows below the new low-water mark are no longer available to the mirror.

| Lab | Change rows before | After | Time to clean | Change-table space after |
|---|---:|---:|---:|---:|
| FCI | 60.1 million | 0 | about 60 min, three passes | 755 MB |
| AG | 81.2 million | 0 | about 37 min, two passes | 1,504 MB |

Both mirrors stayed `Running` and needed no reseed. The deletes ran faster on the AG, on the cached disk, while on the FCI each pass stayed bound by the disk limit.

The same sustained FCI run, before and after the cleanup:

| Measure | Growing change tables | Cleaned change tables |
|---|---:|---:|
| Transactions/s | 181 | 201 |
| `LoadEvents` to endpoint p50 / p95 / max | 340 / 685 / 731 s | 160 / 270 / 300 s |
| `Orders` probe to endpoint p50 / p95 / max | 1,099 / 1,499 / 1,537 s | 938 / 1,121 / 1,149 s |
| Fabric batches / longest gap between batches | 6 / 326 s | 10 / 197 s |
| `Orders` drain after the load ended | 13 min | 9.4 min |

Freshness returned close to the first run on empty tables (145 / 297 s for `LoadEvents`). In production the cleanup job should keep only what the mirror can still need: a retention a little longer than the longest mirroring outage to be tolerated, and a schedule more frequent than the default daily run.

## Operational findings

- **Mirroring compute.** Fabric runs mirroring replication on its own compute and does not charge it to the capacity. The VNet data gateway is charged: 4 CU per member, so one member already needs more than an F2 and the lab ran on smoothed, borrowed capacity (see [Gateway scaling](#gateway-scaling)). Throttling blocked queries and the mirroring REST API; parity was exact three minutes after the capacity was resumed, while a drain normally takes 9–12 minutes, so replication most likely continued during the throttling. A paused capacity stops replication; after a resume, check that `lastSyncDateTime` advances and run **Start replication** if it doesn't. Both mirrors resumed from their CDC position without reseed. With Open Mirroring the item also stayed `Running` without applying files after a resume; the [CDC publisher](../fci/publisher-results.md#capacity-pause-and-full-lab-shutdown) detects this and restarts replication.
- **Tenant governance.** An automation in the lab tenant pauses capacities, deallocates VMs and converts the disks of deallocated VMs to Standard HDD. The orchestrator checks the capacity state, the mirror state and the disk tier before each run.
- **Cold start after a failover.** The first status query after a failover ran for more than 30 seconds on a cold buffer pool; the status phases now allow 300 seconds.
- **Baseline.** `processedRows` in `getTablesMirroringStatus` lags behind the data and counts net changes. The orchestrator now waits until the newest `LoadEvents` row in Fabric matches the source before it records the baseline.

## Conclusions

The FCI held up as well as the AG, and better on the Fabric side, for a reason that follows from how mirroring reads SQL Server. The feed depends on one instance, one log and the CDC capture job. An FCI keeps all three as a single unit that moves between nodes under the same server name, so after a move or a node loss Fabric reconnects to the same instance and resumes. An AG adds two dependencies: CDC capture waits for every synchronous secondary, and Fabric restarts its cycle after a failover to another replica. The AG advantages lie elsewhere: faster client recovery, a second copy of the data, no shared-storage limits, and Microsoft support for mirroring through the listener.

The limits found under stress, and what they call for in production:

| Limit | Seen in | Production measure |
|---|---|---|
| CDC change tables grow with the default three-day retention and Fabric reads them by key | Both; it saturated the FCI shared disk | Set CDC retention a little above the longest mirroring outage to be tolerated and run the cleanup job several times a day; size memory so that the change-table indexes stay cached |
| Shared disks have no host caching and no bursting | FCI | Provision the shared disk for reads plus log writes (a larger Premium SSD tier, Premium SSD v2 or Ultra Disk), or place the log on a separate shared disk |
| Capture stops while a synchronous secondary is down, and the log cannot truncate | AG | Alert on `log_reuse_wait_desc = AVAILABILITY_REPLICA` and switch the lost replica to asynchronous commit (the `Relax` runbook) before the log disk fills |
| Fabric pauses for minutes after each AG failover | AG | Avoid unnecessary failovers and expect a freshness gap of up to about 20 minutes after each one under heavy load |
| `Orders`-type tables land in batches of about 180,000 rows every 3–4 minutes | Both | At sustained rates above about 1,000 row changes per second on one table, expect freshness in tens of minutes during peaks |
| Each VNet gateway member consumes 4 CU | Both | Size the capacity for the gateway members plus queries; an F2 cannot carry even one member continuously |

Under these conditions both topologies are viable for near-real-time analytics. For an FCI, the shared disk and the unsupported status are the decisive points to weigh; for an AG, the CDC dependency on synchronous secondaries and the Fabric pause after failover.
