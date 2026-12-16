# cdc-publisher: SQL Server CDC to Fabric Open Mirroring

`cdc-publisher` is a single Windows binary written in Rust. It reads SQL Server change data capture (CDC) tables through the FCI virtual network name and publishes them to the landing zone of a Fabric Open Mirroring item. It implements the Must items of the [publisher requirements](../publisher-requirements.md) that the FCI acceptance test depends on; the [implementation status](../publisher-requirements.md#implementation-status) lists what is done and what remains. The [Python prototype](../publisher/README.md) was the first stage and remains the reference for the landing-zone protocol. Test results are in [publisher results](../publisher-results.md).

![CDC publisher architecture](../../../docs/fci-publisher.svg)

## Design

**One worker per table.** The process discovers the selected CDC capture instances at start and runs one thread per table. Each worker owns an ordered stream for its table: it reads, converts, publishes and checkpoints one batch at a time. Tables are independent, so a stopped or retrying table does not hold up the others.

**Initial load while writers run.** For a new table, the worker records `L0`, the CDC maximum LSN, and reads the table in key-ordered chunks of `snapshot_chunk_rows` with a keyset predicate on the primary key. Snapshot files carry no `__rowMarker__`, so Fabric can use its direct staging path. When the last chunk is read, the worker records the time of the read plus `reconcile_margin_s` and starts streaming from the LSN after `L0`. Changes committed before that time are published as upserts (marker `4`), because the snapshot may already contain them; later inserts use marker `0`.

**Change batches.** Each step reads the change table `cdc.<instance>_CT` from the committed LSN to `sys.fn_cdc_get_max_lsn()`, ordered by `__$start_lsn`, `__$command_id`, `__$seqval`, `__$operation`, up to `max_rows_per_file` rows. A batch always ends on a transaction boundary; a single transaction larger than the limit is published whole. Updates whose key is unchanged become marker `1`; key changes become a delete of the old key followed by an insert of the new key; within one statement, deletes precede writes. After a published batch the worker waits `batch_window_ms` before the next read.

**Atomic, immutable publication.** For every file the worker:

1. writes the Parquet bytes (Snappy, validated by reading the footer back) and a pending record to the local state directory, with fsync;
2. uploads them to `_stage_<name>` with a `sha256` property;
3. renames the staged file to its 20-digit sequence name with `If-None-Match: *`;
4. commits the checkpoint (next sequence number, committed LSN) and removes the pending record.

After a crash the pending record is replayed first: if the final file exists with the same hash, the worker only commits; a different file under the same name stops the table. Every final path is written once.

**One active publisher.** A file lock on the state directory stops a second process on the same host. A session-owned SQL application lock (`sp_getapplock`), checked every 5 s, stops a second host; a worker that loses the lock drops its in-memory state and reloads it from disk after the lock returns. The lock lives in the source database, so it moves with the FCI.

**Failures.** Transient errors (SQL connection loss, FCI failover, HTTP errors, network outages) are retried with exponential backoff and equal jitter, capped at `max_backoff_s`. Conditions that need an operator stop only the affected table and are written to `status.json`: DDL recorded in `cdc.ddl_history`, a CDC retention gap, changed captured columns, a conflicting file in the landing zone. The process exits with code 3 when every table has stopped.

**Capture job health.** Every 30 s the main loop reads `sys.dm_cdc_log_scan_sessions` on the lock connection. When the last log scan, empty scans included, is older than `capture_alert_s`, or its latency exceeds it, the publisher logs `capture.stalled` once and reports `capture.healthy = false`; it logs `capture.recovered` when scans resume. Starting the capture job requires `db_owner`, so the publisher only reports it. On a readable AG secondary the capture job runs on the primary and no local scan sessions exist; with VIEW SERVER STATE the publisher then measures how far the newest `cdc.lsn_time_mapping` entry trails the last redone commit and reports it as `cdc_lag_s` with `role = secondary`.

**Mirror watch.** Every `mirror_watch_s` the main loop reads `getMirroringStatus` and `getTablesMirroringStatus` of the mirrored database through the Fabric REST API, with the same identity and the `https://api.fabric.microsoft.com` audience. For each table it compares the oldest publish that Fabric has not synced with `lastSyncDateTime`:

- unapplied files older than `mirror_stale_alert_s` raise `mirror.table_stale`, and `mirror.table_caught_up` follows when Fabric passes them;
- a table is stuck when it is stale and its `lastSyncDateTime` has not changed for `mirror_stale_alert_s` either, so a large table that merges minutes apart is not treated as stuck;
- when the item is `Paused`, or `Running` with a stuck table, and `mirror_auto_start` is on, the publisher calls `startMirroring` (`mirror.started` with the reason), at most every 5 minutes and only while it holds the SQL lock;
- when a table's `lastSyncDateTime` has moved and `endpoint_refresh_s` has elapsed since the previous request, the publisher calls [`refreshMetadata`](https://learn.microsoft.com/rest/api/fabric/sqlendpoint/items/refresh-sql-endpoint-metadata) on the SQL analytics endpoint of the item (`endpoint.refreshed` with the per-table result), on a separate thread and only while it holds the SQL lock. The endpoint ID is read once from the item properties (`endpoint.found`).

The watch needs the workspace and item IDs in `target.landing_zone`; with names it logs `mirror.watch_disabled`. It exists because Fabric did not resume replication on its own after a capacity pause in the [lab tests](../publisher-results.md#capacity-pause-and-full-lab-shutdown).

### Type mapping

The SELECT list converts SQL Server types that Arrow or Parquet cannot carry directly:

| SQL Server | Published as |
|---|---|
| `uniqueidentifier` | string (36 characters) |
| `datetimeoffset` | UTC timestamp (microseconds) |
| `datetime`, `datetime2`, `smalldatetime` | timestamp, microseconds, UTC |
| `time` | string |
| `money`, `smallmoney` | `decimal(19,4)` |
| `tinyint` | `int16` |
| `xml`, `text`, `ntext`, `sql_variant` | string |
| `hierarchyid` | string (`ToString()`) |
| `geometry`, `geography` | WKT string |
| `rowversion`, `image` | binary |

Other numeric, character and binary types keep their type. Key columns must be non-nullable and of a comparable type; `inventory` reports tables that cannot be published and why.

## Build

CI builds and tests on every push under `labs/fci/publisher-rs` ([workflow](../../../.github/workflows/publisher.yml)): `cargo clippy -D warnings` and `cargo test` on Linux, then `cargo test` and a release build on Windows. Builds from `main` replace the `cdc-publisher.exe` asset of the `publisher-latest` prerelease.

To build locally, install Rust stable and, on Windows, Microsoft ODBC Driver 18 for SQL Server, then run `cargo build --release` in this folder.

## Deploy in the FCI lab

`New-FciPublisher.ps1 -Prefix <prefix>` deploys the publisher on the lab domain controller:

- creates the Open Mirroring item `FciPublisher` and starts mirroring;
- enables the DC system-assigned managed identity and makes it workspace Contributor;
- creates a SQL login for the DC computer account with `db_datareader`, `SELECT` on schema `cdc` and `VIEW DATABASE STATE`;
- installs ODBC Driver 18, `cdc-publisher.exe` and `publisher.toml` in `C:\CdcPublisher`, and registers the `CdcPublisher` scheduled task as SYSTEM. Its wrapper restarts the process 10 s after any exit, or 300 s after exit code 3.

`-UpdateOnly` downloads the latest binary and rewrites the configuration; it leaves the task stopped. Start it with `Start-ScheduledTask CdcPublisher` on the DC.

## Configuration

Copy [publisher.toml.example](publisher.toml.example) to `publisher.toml`. Relative paths are resolved against the configuration file.

| Key | Default | Purpose |
|---|---|---|
| `source.server`, `source.database` | | FCI virtual network name (or AG listener) and database |
| `source.authentication` | `windows` | `windows` (process identity) or `sql` with `source.user` and the password in `PUBLISHER_SQL_PASSWORD` |
| `source.encrypt`, `source.trust_server_certificate` | `true`, `false` | TLS settings for ODBC Driver 18 |
| `source.multi_subnet_failover` | `true` | Parallel connection attempts to every IP of the name |
| `source.application_intent` | `ReadWrite` | `ReadOnly` lets an AG listener route the session to a readable secondary |
| `target.landing_zone` | | Landing zone URL of the Open Mirroring item; `PUBLISHER_LANDING_ZONE` overrides it |
| `target.auth` | `msi` | `msi` (Azure VM managed identity, optional `client_id`), `arc` (Azure Arc-enabled server identity through the local HIMDS endpoint; the process must run as SYSTEM or an administrator), `cli` (Azure CLI login) or `env` (`ONELAKE_ACCESS_TOKEN`, and `FABRIC_ACCESS_TOKEN` for the mirror watch) |
| `target.fabric_api` | `https://api.fabric.microsoft.com/v1` | Fabric REST API base used by the mirror watch |
| `publisher.tables` | `["*"]` | `schema.table` names, or `*` for every CDC-enabled table |
| `publisher.batch_window_ms` | `2000` | Pause after a published batch |
| `publisher.max_rows_per_file` | `100000` | Change rows per file, rounded up to a transaction boundary |
| `publisher.snapshot_chunk_rows` | `500000` | Rows per snapshot file |
| `publisher.insert_marker` | `auto` | `auto`: upsert during reconciliation, then insert; `upsert`: always marker 4 |
| `publisher.on_ddl` | `stop` | `stop` the table when DDL is recorded, or `continue` |
| `publisher.reconcile_margin_s` | `5` | Extra seconds of upsert inserts after the snapshot |
| `publisher.max_backoff_s` | `30` | Retry backoff cap |
| `publisher.capture_alert_s` | `120` | Capture job scan age or latency that raises `capture.stalled` |
| `publisher.mirror_watch_s` | `60` | Interval of the mirror watch; `0` disables it |
| `publisher.mirror_auto_start` | `true` | Call `startMirroring` when the item is `Paused` or a table is stuck |
| `publisher.mirror_stale_alert_s` | `600` | Age of unapplied files that raises `mirror.table_stale`; with no sync change for as long, the table is stuck |
| `publisher.endpoint_refresh_s` | `60` | Minimum interval between `refreshMetadata` calls on the SQL analytics endpoint after Fabric applies changes; `0` disables them |

## Commands

| Command | Use |
|---|---|
| `cdc-publisher -c publisher.toml check` | Tests SQL connectivity, CDC visibility, change-table permissions, capture job health, token acquisition, the landing zone and the mirror status; exit code 0 when ready |
| `inventory` | Lists capture instances, keys, columns and whether each table can be published |
| `run [--once]` | Publishes continuously; `--once` stops when every table is idle |
| `status` | Prints `status.json` and every table state |
| `resume <schema.table>` | Accepts recorded DDL or clears a stopped table so the next run continues from its checkpoint |
| `reload <schema.table> [--wait-s N]` | Deletes the table folder in the landing zone, waits until Fabric drops the mirrored table, and removes the local state; the next run reseeds it |

`resume` and `reload` need the running publisher to be stopped, because they change the state directory.

## Operations

**Signals.** The log (`logs/publisher.jsonl`) has one JSON event per line. The main events are `batch.published` (rows, bytes, read and upload times, `latency_ms` from the newest commit, `oldest_latency_ms` from the oldest), `snapshot.chunk`, `table.retry`, `table.stopped`, `lock.acquired`, `lock.connection_lost`, `lock.busy`, `pending.recovered`, `capture.stalled`, `capture.recovered`, `mirror.status`, `mirror.table_status`, `mirror.table_stale`, `mirror.table_caught_up`, `mirror.started` and `mirror.check_failed`. `state/status.json` is rewritten every 5 s with the lock state, capture health, mirror status and per-table phase, last error and stop reason.

**Runbook.**

| Situation | Publisher behaviour | Operator action |
|---|---|---|
| FCI failover or node loss | Retries, reconnects to the new owner, reacquires the lock and continues | None |
| Publisher crash or host restart | The wrapper restarts it; the pending file is completed first | None |
| OneLake or network outage | Retries with capped backoff; publishes the backlog in one batch when the endpoint returns | None |
| Capture job stopped | `capture.stalled`; no new changes to publish | Start the job: `EXEC sys.sp_cdc_start_job @job_type = N'capture'` |
| Fabric capacity paused | `table.retry` with HTTP 404 `CapacityNotActive`; nothing is lost | Resume the capacity. The mirror watch restarts replication if Fabric does not apply the backlog |
| Mirrored database not applying files | `mirror.table_stale`, then `mirror.started` when the table is stuck | If `mirror_auto_start` is off, run **Start replication** in Fabric or call `startMirroring` |
| Host deallocated and started again | The scheduled task starts at boot; `sql.unavailable` until the FCI is online, then the lock and the backlog | None |
| DDL on a captured table | `table.stopped` for that table only | Review the change. Added columns are not captured until a new capture instance exists. Stop the task, run `resume`, start the task |
| CDC retention gap | `table.stopped` with "run reload" | Stop the task, run `reload`, start the task. Extend CDC retention if the outage was planned |
| Conflicting file in the landing zone | `table.stopped` | Investigate other writers; reload the table |

**Limitations.** The state directory is local. A standby publisher on another host needs the same directory on shared storage; with an empty directory it stops the table with "landing folder exists but there is no local state". Adding a column needs a reload of the table to publish the new column. LOB columns are not handled beyond `max text repl size`, and key normalisation for case-insensitive collations is not implemented. The lab runs the publisher as a scheduled task; a production deployment would register it as a Windows service. The [development plan](../publisher-development-plan.md) describes how to close these gaps, starting with shared state for a standby publisher.

## Fault injection

The lab adds fault hooks used by the tests:

- `PUBLISHER_CRASH_AT=after_pending|after_stage|after_rename|after_commit`, optionally with `PUBLISHER_CRASH_TABLE`, makes the process exit with code 75 at that point of the publication sequence.
- `Invoke-FciGuest.ps1 -Phase PublisherChaos -ChaosAction AddColumn|DropColumn|RetentionGap|StopCapture|StartCapture` changes the source database.
- `Invoke-StressTest.ps1 -MirrorFile publisher-mirror.json` runs the stress scenarios against the publisher's mirror.
