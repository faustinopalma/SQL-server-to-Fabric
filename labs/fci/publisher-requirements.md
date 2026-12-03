# Enterprise CDC publisher: requirements

This page lists the functions and performance levels of a production-grade publisher. The publisher moves SQL Server 2022 failover cluster instance (FCI) CDC data into a Fabric Open Mirroring database. The [Python prototype](publisher/README.md) covers one table and pauses writers for the seed; this page defines the target for the Rust implementation.

Priority levels:

- **Must**: required for the FCI acceptance test and for a first production pilot.
- **Should**: required before broad production use.
- **Could**: valuable, can follow later.

Each performance figure is an initial target derived from the reference workload: 3 TB, CRM, BI, Windows applications, same datacenter, no DR. Every target has to be confirmed by measurement in the lab.

## 1. Source connection and FCI behaviour

| # | Requirement | Priority |
|---|---|---|
| S1 | Connect only through the FCI virtual network name (VNN), never to a node name. Use ODBC Driver 18 with TLS, `MultiSubnetFailover=Yes`, explicit login and query timeouts. | Must |
| S2 | Support Windows authentication through a group managed service account (gMSA) and SQL authentication with the secret held in a vault. | Must |
| S3 | Detect an instance restart or failover (connection loss, `sqlserver_start_time` change), reconnect with exponential backoff and jitter, and resume from the durable checkpoint. | Must |
| S4 | After a restart, verify that the CDC capture job is running and catching up (`msdb.dbo.cdc_jobs`, `sys.dm_cdc_log_scan_sessions`). Raise an alert when capture is stopped or its latency exceeds a threshold; optionally start the job with `sys.sp_cdc_start_job` when the operator allows it. | Must |
| S5 | Run with least privilege: `SELECT` on the source tables and CDC functions through the capture instance gating role, `VIEW DATABASE STATE` for monitoring. No `db_owner` at run time. | Must |
| S6 | Limit the load the publisher itself places on SQL Server: bounded concurrent queries, configurable batch size, optional throttling by time window. | Must |

## 2. Inventory and compatibility

| # | Requirement | Priority |
|---|---|---|
| I1 | Discover every user table in the selected databases and schemas, with include/exclude rules. | Must |
| I2 | For each table report: CDC enabled, capture instances and their start LSN, primary key or unique index used as merge key, column types and their mapping, LOB columns, estimated rows and size. | Must |
| I3 | Classify each table as supported, supported with conditions (for example insert-only without key), or unsupported, with the reason. Produce the report before any data moves. | Must |
| I4 | Optionally enable CDC on selected tables with a generated, reviewable script (`sys.sp_cdc_enable_table`), never silently. | Should |
| I5 | Pick up tables added to the scope at run time without restarting the publisher. | Should |

## 3. Initial load without stopping writers

| # | Requirement | Priority |
|---|---|---|
| L1 | Load each table while applications keep writing. Record the CDC high-water mark `L0 = sys.fn_cdc_get_max_lsn()` before the first chunk is read, then stream CDC from the LSN following `L0`. Rows changed during the copy appear both in the snapshot and in the replay; the replay converges because it is applied in commit order. | Must |
| L2 | During the reconciliation window (replayed LSN ≤ LSN reached when the copy finished), publish CDC inserts and updates as upsert (`__rowMarker__ = 4`). Open Mirroring applies marker `0` without a duplicate-key check, so plain inserts would duplicate rows already present in the snapshot. | Must |
| L3 | Read large tables in key-range chunks with `READ COMMITTED` and no table locks; read chunks in parallel across and within tables, bounded by configuration. | Must |
| L4 | Persist progress per chunk so that a restart resumes the copy without re-reading completed chunks. | Must |
| L5 | Publish initial files without `__rowMarker__` so that Fabric can use the direct staging path, then switch the table to marked incremental files. | Must |
| L6 | Fail the load, with a clear message, when its projected duration exceeds the CDC retention period; recommend a longer retention or more parallelism. | Must |
| L7 | Reload a single table (delete folder, wait for the table to disappear, recreate folder, reload) without affecting the others. | Must |

## 4. Change streaming

| # | Requirement | Priority |
|---|---|---|
| C1 | Read changes per capture instance with `cdc.fn_cdc_get_all_changes_<instance>` and `all update old`, ordered by `__$start_lsn`, `__$seqval`, `__$operation`. | Must |
| C2 | Map operations: insert → `0` (or `4` during reconciliation), update after-image → `4` or `1`, delete → `2`, update before-image → used only for key changes. | Must |
| C3 | When an update changes key values, publish a delete of the old key followed by an insert of the new key, as required by Open Mirroring. | Must |
| C4 | Run one ordered stream per table and many tables in parallel, with a global limit on concurrency and memory. Preserve commit order within a table. | Must |
| C5 | Close a batch on the first of: row count, byte size, or time limit. All three are configurable per table class (hot, warm, cold). | Must |
| C6 | Advance the next lower bound with `sys.fn_cdc_increment_lsn`; never skip or re-read a published LSN range. | Must |
| C7 | Optionally collapse several changes to the same key within a batch into the final state, keeping key-change semantics intact. | Could |
| C8 | Expose a per-table watermark (last published commit LSN and its commit time from `sys.fn_cdc_map_lsn_to_time`) so BI users can see how current each table is. | Should |

## 5. Publication to Open Mirroring

| # | Requirement | Priority |
|---|---|---|
| P1 | Use the landing-zone layout `LandingZone/<schema>.schema/<table>/` with `_metadata.json` holding `keyColumns`; write `_partnerEvents.json` at the database level. | Must |
| P2 | Name files with 20 digits in a contiguous sequence per table (`SequentialFileName` detection), and place `__rowMarker__` as the last column. | Must |
| P3 | Publish atomically: upload to an underscore-prefixed name or to `_scratchPad`, validate the Parquet file, then rename with the ADLS Gen2 rename operation. Never publish partial or zero-byte files. | Must |
| P4 | Treat every final path as immutable. Keep a durable batch → file-number assignment; on recovery, check whether the file already exists and matches the assignment before advancing or retrying. Stop on conflicts. | Must |
| P5 | Write Parquet through Arrow with valid physical/logical type pairs and Snappy or ZSTD compression. Target file sizes are tuned by measurement. | Must |
| P6 | Upload several tables in parallel with retry, backoff and idempotent rename. | Must |
| P7 | Read the Fabric mirroring status (REST API for mirrored databases) and surface per-table errors and processed counts. | Should |
| P8 | After Fabric applies new changes, request the metadata refresh of the SQL analytics endpoint, rate-limited, so queries do not wait for the endpoint's own sync. | Should |

## 6. Data types and value fidelity

| # | Requirement | Priority |
|---|---|---|
| T1 | Provide a documented mapping for every SQL Server type, with tests: exact numerics (`decimal` up to precision 38, `money`), `date`, `time`, `datetime`, `datetime2(7)`, `datetimeoffset`, `uniqueidentifier`, `bit`, character and binary types. | Must |
| T2 | Define the policy for values that exceed the destination precision, for example the 100 ns resolution of `datetime2(7)` versus microsecond timestamps, and `datetimeoffset` normalised to UTC with the offset kept in a companion column. | Must |
| T3 | Publish `xml`, `sql_variant`, `hierarchyid`, `geography` and `geometry` as string (JSON or WKT) or binary, as the Open Mirroring column guidance recommends. | Must |
| T4 | Handle LOB columns end to end. Check the `max text repl size` server option, which limits the LOB size captured by CDC. Update rows must carry full row data, so a LOB missing from an update image is re-read from the source. | Must |
| T5 | Normalise key values to match SQL Server equality: trailing spaces in `char`/`varchar` keys and case-insensitive collations can make two keys equal in SQL Server and different in Fabric. Report affected tables and apply a documented normalisation. | Must |

## 7. Schema evolution

| # | Requirement | Priority |
|---|---|---|
| D1 | Detect DDL on captured tables (`cdc.ddl_history`, new capture instances) before publishing the next batch. | Must |
| D2 | Add column: create the second capture instance, switch from the old to the new instance at the new instance's start LSN, keep publishing. | Must |
| D3 | Drop a nullable column: continue; drop a non-nullable column, change a type, rename a column or change the key: rebuild the table automatically or after approval, according to policy. | Must |
| D4 | Respect the limit of two capture instances per table and retire the old one when the switch is complete. | Must |

## 8. State, checkpoints and publisher availability

| # | Requirement | Priority |
|---|---|---|
| R1 | Store per table: phase (loading, reconciling, streaming), chunk progress, last published LSN and seqval, next file number, batch → file assignment. Writes are crash-safe and fsynced. | Must |
| R2 | Allow exactly one active publisher per mirrored database, enforced by a lease or lock, so that a second instance can never write the same sequence. | Must |
| R3 | Support an active/passive pair: the passive instance takes over within the lease timeout and resumes from the shared state. The state store choice (a table on the FCI instance, a file in the landing zone, or Azure storage) is decided in the design phase. | Should |
| R4 | Survive `kill -9` at every step (after read, after upload, after rename, after checkpoint) without loss, duplication or sequence gaps. | Must |

## 9. Retention, gaps and validation

| # | Requirement | Priority |
|---|---|---|
| V1 | Before each read, compare the checkpoint with `sys.fn_cdc_get_min_lsn`. If the checkpoint is older, stop the table, alert, and offer a single-table reload. | Must |
| V2 | Warn when the backlog age reaches a configurable share of the CDC retention (default 4,320 minutes) and when the transaction log cannot be truncated because of capture (`log_reuse_wait_desc = REPLICATION`). | Must |
| V3 | Validate parity per table: row count and an order-independent checksum computed on SQL Server and on the Fabric SQL analytics endpoint, at a chosen watermark. Support validation of a key range for large tables. | Must |
| V4 | Detect changes that CDC does not capture, such as bulk operations on partitions, through scheduled parity checks, and repair by reloading the table. | Should |

## 10. Operations and security

| # | Requirement | Priority |
|---|---|---|
| O1 | Ship as a single Windows x64 binary that runs as a Windows service, with a TOML configuration file and environment-variable overrides. | Must |
| O2 | CLI commands: `inventory`, `plan`, `load`, `run`, `status`, `reload <table>`, `validate <table>`, `drain` (graceful stop after flushing open batches). | Must |
| O3 | Structured JSON logs; metrics through OpenTelemetry or a Prometheus endpoint: rows and bytes per second, files published, backlog in LSN and seconds, end-to-end latency, retries, errors, per-table phase. | Must |
| O4 | Health endpoint for the service manager and for the passive instance. | Should |
| O5 | Authenticate to OneLake with a service principal using a certificate or a managed identity; keep secrets in Azure Key Vault or Windows DPAPI, never in the configuration file. | Must |
| O6 | Reach OneLake through private connectivity where the customer requires it; local spool files sit on an encrypted volume and are removed after publication. | Should |
| O7 | Publish an operator runbook: install, upgrade, failover behaviour, reload, retention incidents. | Must |

## 11. Performance targets

Assumptions for sizing (hypotheses to measure): average row size 400 bytes on the wire, average change rate 2,000 rows/s, peak 10,000 rows/s, up to 1,000 tables of which a few dozen are hot.

| Metric | Target | Measured at |
|---|---|---|
| Sustained change throughput | ≥ 30,000 rows/s aggregate (3× assumed peak), about 12 MB/s | Publisher output, 1 h at constant load |
| Initial load throughput | ≥ 150 MB/s read from SQL Server, which loads 3 TB in about 6 h; configurable lower to protect production | Per-table and total |
| Publisher latency | p95 ≤ 10 s from commit time of the last row in a batch to final rename | Per batch |
| End-to-end latency | p95 ≤ 60 s from commit to row visible on the SQL analytics endpoint at average load. The Fabric apply share is measured separately. | Probe table updated every second |
| CDC capture latency | Measured, not owned by the publisher; tuned through `sys.sp_cdc_change_job` (defaults: `maxtrans` 500, `maxscans` 10, `pollinginterval` 5 s) | `sys.dm_cdc_log_scan_sessions` |
| Recovery after FCI failover | Publishing resumes ≤ 60 s after the instance is online; zero lost and zero duplicated rows; same mirror, no reseed | Planned move and node loss under peak load |
| Backlog drain | ≥ 3× the change rate that caused the backlog | After a 30 min publisher outage at peak |
| Publisher restart | Back to streaming ≤ 30 s after process start | `kill -9` tests |
| Resource bounds | Memory ≤ configurable cap (default 4 GB); 4 vCPU sustain the throughput target | Process metrics |
| Load on SQL Server | Publisher queries add ≤ 5% CPU at average load; capture job overhead reported separately | SQL Server DMVs |
| Scale | 1,000 tables in scope, 100 hot tables streaming concurrently, tables up to 1 TB | Synthetic schema |
| Endurance | 72 h soak at average load with periodic peaks and two failovers, parity at the end | Soak test |

## 12. Acceptance tests

1. Inventory report on the synthetic schema, including tables without keys, LOB columns, case-insensitive text keys and every supported type.
2. Initial load of all tables while the workload runs at peak, then parity.
3. Streaming at sustained and peak load for one hour each, with latency percentiles.
4. Planned FCI role move and forced node loss at peak load, then parity on the same mirror.
5. `kill -9` of the publisher at each publication step, then parity and file sequence check.
6. Schema changes: add column, drop nullable column, type change with table rebuild.
7. Retention gap: stop the publisher beyond retention and confirm it stops the table and offers a reload.
8. 72 h soak test.

## Implementation status

Status of the [Rust publisher](publisher-rs/README.md) after the FCI lab tests in [publisher results](publisher-results.md). **Done** means implemented and exercised in the lab; **Partial** names the missing part.

| Area | Done | Partial | Open |
|---|---|---|---|
| Source and FCI | S1, S3, S4 (alert only) | S2: Windows authentication through the process identity and SQL authentication from an environment variable, no vault. S5: the lab login has `db_datareader`, `SELECT` on schema `cdc` and `VIEW DATABASE STATE`. S6: one query per table at a time and a row limit per file, no time-window throttling | |
| Inventory | | I1: every CDC-enabled table or a list of names, no exclude rules. I2–I3: `inventory` reports capture instance, start LSN, keys, columns, projected types and the reasons a table cannot be published; no row or size estimates | I4, I5 |
| Initial load | L1, L2, L4, L5, L7 | L3: one key-ordered reader per table, tables in parallel, no parallel chunks within a table | L6 |
| Change streaming | C1 (reads `cdc.<instance>_CT` directly, in the same order), C2, C3, C6 | C4: one ordered stream per table with every table in parallel, no global concurrency or memory limit. C5: row limit and pause between batches, no byte limit or table classes. C8: each batch logs the commit time of its newest and oldest change | C7 |
| Publication | P1–P6, P8 | P7: the mirror watch reads the item and table status and `lastSyncDateTime`, flags tables whose files are not applied and restarts replication; it does not report processed counts or table error details | |
| Data types | T3 | T1: mapping documented and unit-tested, `time` is published as a string. T2: `datetimeoffset` is normalised to UTC without an offset column | T4, T5 |
| Schema evolution | D1 | D3: the table stops on any DDL; `resume` continues with the old column set and `reload` reseeds it | D2, D4 |
| State and availability | R1, R2, R4 | | R3: the state directory is local; the [development plan](publisher-development-plan.md#step-1-shared-state-for-a-standby-publisher) describes the shared state |
| Retention and validation | V1 | V3: parity is checked by a lab script (row counts and sums on SQL Server and the SQL analytics endpoint) | V2, V4 |
| Operations | O5 (managed identity), O7 | O1: single binary with TOML configuration, run as a scheduled task with a restart wrapper. O2: `check`, `inventory`, `run`, `status`, `resume`, `reload`; no `plan`, `validate` or `drain`. O3: structured JSON logs, no metrics endpoint. O4: `status.json` rewritten every 5 s | O6 |

Measured against the [performance targets](#11-performance-targets) at the scale of the lab (F2 capacity, two tables, 9,300 row changes per second at most):

| Metric | Lab result | Against the target |
|---|---|---|
| Publisher latency | 1–2.5 s per batch at light load; p95 2.3 s, max 3.0 s at 9,300 row changes per second | Met |
| End-to-end latency | `LoadEvents` p95 111 s at light load, 71–117 s at 200 transactions per second, 98–190 s with FCI failovers under that load | Not met at F2; the Fabric apply share dominates |
| Recovery after FCI failover | Publishing resumed about 1 s after the instance was online, also under stress (lock back 12–27 s after a move, 56 s after a VM loss); no loss, no duplicate, no reseed | Met |
| Publisher restart | Lock and SQL connection within 150 ms of process start | Met |
| Load on SQL Server | SQL Server CPU 18% average under stress against 39–40% with native mirroring | Publisher share not isolated; lower than native mirroring |
| Sustained throughput, initial load, scale, endurance | 9,300 row changes per second for 15 minutes; 21 million rows in 30 s; two tables; no soak | Not measured at the target scale |

## Sources

- [Open Mirroring landing zone requirements and formats](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-landing-zone-format)
- [Best practices for Open Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-best-practices)
- [Change data capture functions](https://learn.microsoft.com/en-us/sql/relational-databases/system-functions/change-data-capture-functions-transact-sql)
- [sys.sp_cdc_change_job](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sys-sp-cdc-change-job-transact-sql)
- [SQL Server mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations)
