# CDC publisher results

These tests ran the [Rust CDC publisher](publisher-rs/README.md) against the two-node SQL Server 2022 FCI of this lab and the Open Mirroring item `FciPublisher`. Each test injected one fault while the synthetic workload wrote through the FCI virtual name, then compared SQL Server and the Fabric SQL analytics endpoint. The tests started with light load to isolate the publisher's behaviour and ended with the stress load used for native mirroring.

![Rust CDC publisher architecture](../../docs/fci-publisher.svg)

## Summary

- Every test ended with exact parity between SQL Server and Fabric (row counts, ID sums, amount sums and the highest event ID) on the same Open Mirroring item, without a reseed except where the test asked for one.
- The publisher loaded 21.1 million `Orders` rows and 1.4 million `LoadEvents` rows while writers ran, in about 30 seconds, and switched to streaming without pausing the workload.
- FCI role moves and node losses were transparent: the publisher reconnected to the new owner about one second after the instance came online and resumed from its checkpoint.
- Process kills at every step of the publication sequence, a 4-minute OneLake outage and a second publisher instance caused no duplicate, no gap and no lost change.
- Conditions that need a decision stopped only the affected table, with the reason in `status.json`: DDL on a captured table and a CDC retention gap. A stopped capture job raised an alert and the backlog was published when capture resumed.
- Capacity pauses and a full lab shutdown lost nothing. After a capacity resume Fabric did not apply new files until replication was started again; the publisher now detects this through the Fabric REST API and restarts replication itself.
- The publisher adds 1–3 seconds per batch, also under stress. At light load `LoadEvents` rows reached the SQL analytics endpoint after about 55 seconds at the median.
- Under the sustained stress load of the native runs, about 200 transactions per second, freshness was much better than with native mirroring: `LoadEvents` p50 / p95 31 / 117 s against 145–160 / 270–297 s, and `Orders` 33 / 119 s against 938 / 1,121 s. SQL Server CPU fell from about 40% to 18%.
- The tests found five defects, all fixed and retested.

## Environment

| Item | Value |
|---|---|
| Source | SQL Server 2022 Developer FCI, two `Standard_D2s_v5` nodes, shared Premium SSD, database `FciMirrorLab` with CDC on `dbo.Orders` and `dbo.LoadEvents`, capture polling 1 s |
| Publisher | `cdc-publisher.exe` built by CI, scheduled task as SYSTEM on the domain controller (`Standard_D2s_v5`), ODBC Driver 18, managed identity with workspace Contributor |
| Configuration | `batch_window_ms` 2000, `max_rows_per_file` 100,000, `snapshot_chunk_rows` 500,000, `max_backoff_s` 30, `capture_alert_s` 120; for the capacity tests also `mirror_watch_s` 60, `mirror_stale_alert_s` 600 |
| Fabric | F2 capacity, Open Mirroring item `FciPublisher`; the native mirror of the same database was paused during these tests |
| Workload | `Workload` phase of `Invoke-FciGuest.ps1`: paced inserts, updates and deletes on `Orders`, one `LoadEvents` row per operation, 2–20 operations per second; stress tests used the [stress harness](../stress/README.md) |
| Measurement | Publisher log `batch.published` (`latency_ms` from the newest commit in the batch), the Fabric watcher for `LoadEvents` visibility, `Measure-FciLanding.ps1` for OneLake landing, and parity aggregates |

## Initial load while writers run

| Table | Rows | Files | Duration | Notes |
|---|---:|---:|---:|---|
| `dbo.Orders` | 21.1 million | 43 | about 30 s | Per 500,000-row chunk: about 400 ms to read, 200 ms to upload |
| `dbo.LoadEvents` | 1.42 million | 3 | a few seconds | Reloaded later in 5.6 s during the retention-gap test |

Fabric ingested both tables from the snapshot files without row markers. The first incremental files after the snapshot carried inserts as upserts until the reconciliation time had passed, so rows written during the copy did not duplicate.

## Light-load baseline

300 seconds at 10 operations per second, 3,000 events:

| Measure | Value |
|---|---|
| Publisher batch latency (newest commit to final rename) | about 2.4 s |
| `LoadEvents` commit to SQL analytics endpoint, p50 / p95 / max | 54.8 / 110.9 / 125.8 s |
| Errors | none |
| Parity | exact once `Orders` caught up; the first check read 3 orders behind because Fabric ingests tables independently |

## Failure tests

| Test | Fault | Publisher behaviour | Result |
|---|---|---|---|
| Crash points | Process exit at each step: after the pending record, after the staged upload, after the rename, after the checkpoint; 300 operations before each | On restart the pending record was completed first: republished after the first two points, recognised as already present after the rename | Exact parity, contiguous file sequence |
| Planned FCI move | `Move` from one node to the other at +120 s, 20 transactions/s with 5 rows, 300 s | SQL connection and application lock lost; reconnected to the new owner in about 5 s; batch latency max 1.8 s | Exact parity; `LoadEvents` to endpoint p50 115 s, p95 265 s; OneLake landing p50 42 s |
| Node loss | Owner VM stopped without guest shutdown for 300 s, same load, 420 s | `table.retry` on SQL errors, `lock.connection_lost`, then reconnect and `lock.acquired` on the surviving node about 1 s after the instance was online; 341 batches | Client outage 44.9 s; batch latency 45.4 s across the outage, 2.1 s otherwise; exact parity |
| Kill loop | `Stop-Process -Force` six times at random 12–26 s intervals during a 300 s workload | The wrapper restarted the process after about 10 s each time; lock and SQL connection within 150 ms of start; one kill fell between rename and checkpoint and was recognised as already present | Exact parity, no duplicates |
| OneLake outage | Windows Firewall blocked outbound TCP 443 for the publisher for 262 s, with a process kill, during a 420 s workload | Kept SQL and the lock; retried the pending file with backoff; published the backlog in one file per table when the block was removed | Exact parity; led to the jitter fix below |
| Second instance | A second process on the same state directory, and one with a copied configuration and its own state directory | Same directory: refused by the file lock. Separate directory: refused by the SQL application lock, idle without creating state | Active instance unaffected; led to the lock-order fix below |
| DDL | `ALTER TABLE dbo.Orders ADD` a nullable column, workload, `resume`; then `DROP COLUMN`, workload, `resume` | `table.stopped` for `dbo.Orders` only, with the `cdc.ddl_history` count; `LoadEvents` kept streaming; after `resume` the backlog went out in one batch | Exact parity; the capture instance kept the original columns |
| CDC retention gap | Publisher stopped, workload, `sys.sp_cdc_cleanup_change_table` on `LoadEvents` up to the maximum LSN, publisher started | `table.stopped` for `LoadEvents` with "run reload"; `Orders` continued | `reload` deleted the folder, Fabric dropped the table after 110 s, the next run reseeded 1.45 million rows in 5.6 s; exact parity |
| Capture job stopped | `sys.sp_cdc_stop_job` during a 240 s workload, then `sys.sp_cdc_start_job` | `capture.stalled` when the last scan was 130 s old, `capture.healthy = false` in `status.json`, no batches; `capture.recovered` after the start, backlog of 2,400 rows in one batch per table | Exact parity |
| Workspace role removed | Contributor role of the publisher identity removed for 5 minutes, then for 25 minutes, under load | Publishing continued in both windows with no retry and no HTTP 403: 1,485 batches and 8,276 rows in the 25-minute window, batch latency max 6.5 s | Exact parity |

**Removing the workspace role is not an immediate stop.** OneLake kept accepting writes from an identity whose workspace role had been removed for at least 25 minutes, as the [nested lab](../nested/results.md#test-3-fabric-permissions-of-the-node-identities-sql-server-2025) observed for native mirroring with SQL Server 2025. To stop replication at once, stop the publisher or the mirroring item; plan role changes as a slow control.

## Capacity pause and full lab shutdown

**Capacity paused while writers run.** The F2 capacity was paused, the workload ran 300 seconds at 10 operations per second, and the capacity was resumed. The test ran three times.

- **Publisher.** OneLake rejected every write with HTTP 404 `CapacityNotActive`. Each table kept its pending file and retried with backoff, about every 22 seconds; nothing was published and nothing was lost. Within 15 seconds of the resume the publisher completed the pending files and published the backlog in one more file per table.
- **Fabric.** After the resume the mirrored database did not apply the new files. Once it reported `Paused`; in the other runs it reported `Running` with both tables `Replicating` while `lastSyncDateTime` stood at the time of the pause, and files written 13 minutes later were not applied either. `startMirroring` restarted the item: the table list was empty for a few seconds, then the backlog was applied within 30 seconds, without a reseed.
- **Mirror watch.** With the [mirror watch](publisher-rs/README.md#design) of the final build, the publisher logged `mirror.table_stale` for both tables 10 minutes after the first unapplied file, called `startMirroring` with the reason `tables_stuck` 8 seconds later, and Fabric applied the backlog 21 seconds after that. Parity was exact with no manual action.

**Full lab shutdown.** An automation in the subscription paused the capacity, deallocated every lab VM, including the publisher host and both FCI nodes, and converted their OS disks to Standard HDD. After the disk tier was restored and the VMs were started, the scheduled task started the publisher at boot. It logged `sql.unavailable` until the FCI was online, about 2 minutes, then took the application lock and continued from its checkpoint. The mirrored database was `Paused` and needed `startMirroring`, which led to the mirror watch. Parity was exact with no reseed.

## Sustained stress compared with native mirroring

The publisher ran the `Sustained` scenario of the [stress harness](../stress/README.md) with the settings of the native runs: 4 streams, 20 rows per transaction, 250 transactions per second offered, 900 seconds, on the same FCI, the same F2 capacity and the same 23-million-row `Orders` table. The native columns are the first FCI run and the third run with cleaned change tables from the [stress results](../stress/stress-results.md#sustained-load).

| Measure | CDC publisher | Native, first run | Native, third run |
|---|---:|---:|---:|
| Transactions/s (row changes/s) | 201.5 (9,267) | 213 | 201 |
| Commit latency p50 / p95 / max | 4.5 / 23.6 / 1,300 ms | – / 30 / – ms | – / 33 / – ms |
| SQL Server CPU avg / max | 18 / 56% | 40 / 86% | 39 / 85% |
| Shared disk IOPS avg / max | 414 / 572 | 407 / 1,107 | 474 / 1,110 |
| CDC capture lag max | 2.5 s | – | – |
| Publisher batch latency p50 / p95 / max | 1.0 / 2.3 / 3.0 s | – | – |
| Domain controller CPU avg / max (publisher host) | 16 / 58% | 7 / 36% | 6 / 16% |
| `LoadEvents` to endpoint p50 / p95 / max | 31 / 117 / 161 s | 145 / 297 / – s | 160 / 270 / 300 s |
| `Orders` probe to endpoint p50 / p95 / max | 33 / 119 / 163 s, 1,813 of 1,813 seen | – | 938 / 1,121 / 1,149 s |
| OneLake landing p50 / p95 | 38 / 138 s | 111 / 293 s | 121 / 217 s |
| Fabric batches / longest gap between batches | 14 / 61 s | 10 / – | 10 / 197 s |
| Largest `Orders` batch | 560,070 rows | about 720,000 rows | about 737,000 rows |

- **Freshness.** `LoadEvents` reached the SQL analytics endpoint four to five times sooner at the median and more than twice as soon at the 95th percentile. The difference is largest on `Orders`, which carries 98% of the changes: probes were visible after 33 s at the median against 15 minutes in the native run, and every probe was visible within 163 s, so no `Orders` drain followed the load.
- **Source load.** SQL Server CPU halved and the IOPS peaks fell by half. The publisher reads each change table once, as an LSN range in clustered-index order, on the instance itself; native mirroring reads the change tables by key through the gateway. The publisher's own cost moved to its host: 16% average CPU on a 2-vCPU VM.
- **Fabric ingestion.** The publisher wrote 782 files in 15 minutes, one per table about every 2.4 seconds, with 21,500 `Orders` rows per file on average. Fabric merged them in 14 batches, never more than 61 seconds apart, so the interval between batches stayed short even at 9,300 row changes per second.
- **Errors.** No retry, no client outage, no publisher error. The workload ran on one node; failover under stress was covered by the native runs and, for the publisher, by the planned-move and node-loss tests at lower rates.

Parity was exact after the run. An automation in the subscription paused the capacity four minutes after the load ended, so the final check ran after the capacity was resumed; see [Capacity pause and full lab shutdown](#capacity-pause-and-full-lab-shutdown).

## Defects found and fixed

## Defects found and fixed

| Found in | Defect | Fix |
|---|---|---|
| First start | OneLake rejected the `x-ms-properties` header on the `PATCH` flush (HTTP 400 `UnsupportedHeader`) | Properties are set only when the file is created |
| OneLake outage | Both table workers retried in lockstep with a fixed 60 s cap, so the first retry after the outage came 52 s late | Exponential backoff with equal jitter and a configurable cap, `max_backoff_s`, default 30 s |
| Second instance | Workers loaded or created state before checking the application lock and kept in-memory state while another instance held it | The lock check comes first; a worker that loses the lock drops its state and reloads it from disk |
| Capture job stopped | No signal when the CDC capture job stopped: the publisher simply saw no changes | Capture health check every 30 s from `sys.dm_cdc_log_scan_sessions`, `capture.stalled` and `capture.recovered` events, health in `status.json` and in `check` |
| Capacity pause | After a capacity resume Fabric did not apply new files, either `Paused` or `Running` with `lastSyncDateTime` standing still, and the publisher kept publishing files that Fabric did not apply | Mirror watch through the Fabric REST API: `mirror.table_stale` when files stay unapplied, and `startMirroring` when the item is `Paused` or a table makes no sync progress for `mirror_stale_alert_s` |

The DDL test also corrected the lab's chaos status query, which counted `cdc.ddl_history` rows by the source object ID instead of the change table's object ID.

## Where the latency goes

| Stage | Typical time |
|---|---|
| CDC capture (polling interval 1 s) | 1–2 s |
| Publisher: pause between batches, read, Parquet, upload, rename | 1–3 s per batch, also at 9,300 row changes per second |
| Fabric: file in the landing zone to rows in the mirrored table | `LoadEvents` p50 32–42 s; at light load `Orders` merged into its 21-million-row Delta table several minutes apart, under stress Fabric merged both tables at most 61 s apart |
| Mirrored table to SQL analytics endpoint | tens of seconds to minutes, after the endpoint's metadata sync |

The publisher's share is small and constant. Fresher data at the endpoint depends on the Fabric capacity and on the size of the target table rather than on the publisher.

## Not tested

Active/passive publishers on two hosts with shared state, tables without a primary key, LOB columns beyond `max text repl size`, case-insensitive text keys, and a capture-instance switch after an added column. The [implementation status](publisher-requirements.md#implementation-status) lists the requirements still open.
