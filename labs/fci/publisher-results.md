# CDC publisher results

These tests ran the [Rust CDC publisher](publisher-rs/README.md) against the two-node SQL Server 2022 FCI of this lab and the Open Mirroring item `FciPublisher`. Each test injected one fault while the synthetic workload wrote through the FCI virtual name, then compared SQL Server and the Fabric SQL analytics endpoint. The tests started with light load to isolate the publisher's behaviour and ended with the stress load used for native mirroring.

![Rust CDC publisher architecture](../../docs/fci-publisher.svg)

## Summary

- Every test ended with exact parity between SQL Server and Fabric (row counts, ID sums, amount sums and the highest event ID) on the same Open Mirroring item, without a reseed except where the test asked for one.
- The publisher loaded 21.1 million `Orders` rows and 1.4 million `LoadEvents` rows while writers ran, in about 30 seconds, and switched to streaming without pausing the workload.
- FCI role moves and node losses were transparent: the publisher reconnected to the new owner about one second after the instance came online and resumed from its checkpoint.
- Process kills at every step of the publication sequence, a 4-minute OneLake outage and a second publisher instance caused no duplicate, no gap and no lost change.
- Conditions that need a decision stopped only the affected table, with the reason in `status.json`: DDL on a captured table and a CDC retention gap. A stopped capture job raised an alert and the backlog was published when capture resumed.
- The publisher adds 1–2.5 seconds per batch. End-to-end freshness depends on Fabric ingestion: `LoadEvents` rows reached the SQL analytics endpoint after about 55 seconds at the median at light load, and `Orders`, with 21 million rows, applied changes in merges several minutes apart.
- The tests found four defects, all fixed and retested.

## Environment

| Item | Value |
|---|---|
| Source | SQL Server 2022 Developer FCI, two `Standard_D2s_v5` nodes, shared Premium SSD, database `FciMirrorLab` with CDC on `dbo.Orders` and `dbo.LoadEvents`, capture polling 1 s |
| Publisher | `cdc-publisher.exe` built by CI, scheduled task as SYSTEM on the domain controller (`Standard_D2s_v5`), ODBC Driver 18, managed identity with workspace Contributor |
| Configuration | `batch_window_ms` 2000, `max_rows_per_file` 100,000, `snapshot_chunk_rows` 500,000, `max_backoff_s` 30, `capture_alert_s` 120 |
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

## Defects found and fixed

| Found in | Defect | Fix |
|---|---|---|
| First start | OneLake rejected the `x-ms-properties` header on the `PATCH` flush (HTTP 400 `UnsupportedHeader`) | Properties are set only when the file is created |
| OneLake outage | Both table workers retried in lockstep with a fixed 60 s cap, so the first retry after the outage came 52 s late | Exponential backoff with equal jitter and a configurable cap, `max_backoff_s`, default 30 s |
| Second instance | Workers loaded or created state before checking the application lock and kept in-memory state while another instance held it | The lock check comes first; a worker that loses the lock drops its state and reloads it from disk |
| Capture job stopped | No signal when the CDC capture job stopped: the publisher simply saw no changes | Capture health check every 30 s from `sys.dm_cdc_log_scan_sessions`, `capture.stalled` and `capture.recovered` events, health in `status.json` and in `check` |

The DDL test also corrected the lab's chaos status query, which counted `cdc.ddl_history` rows by the source object ID instead of the change table's object ID.

## Where the latency goes

| Stage | Typical time |
|---|---|
| CDC capture (polling interval 1 s) | 1–2 s |
| Publisher: pause between batches, read, Parquet, upload, rename | 1–2.5 s per batch |
| Fabric: file in the landing zone to rows in the mirrored table | `LoadEvents` p50 32–42 s; `Orders` merges into a 21-million-row Delta table several minutes apart |
| Mirrored table to SQL analytics endpoint | tens of seconds to minutes, after the endpoint's metadata sync |

The publisher's share is small and constant. Fresher data at the endpoint depends on the Fabric capacity and on the size of the target table rather than on the publisher.

## Not tested

Active/passive publishers on two hosts with shared state, tables without a primary key, LOB columns beyond `max text repl size`, case-insensitive text keys, and a capture-instance switch after an added column. The [implementation status](publisher-requirements.md#implementation-status) lists the requirements still open.
