# Rust publisher: development plan

This plan describes how to take the [Rust publisher](publisher-rs/README.md) from the lab to production. The first step adds an active/passive pair with shared state (requirement [R3](publisher-requirements.md#8-state-checkpoints-and-publisher-availability)), which today is the only open item in the State and availability area of the [implementation status](publisher-requirements.md#implementation-status). The [later steps](#later-steps) cover the other open and partial requirements.

## Step 1: shared state for a standby publisher

### Current behaviour

- **Choice of the active publisher.** Every publisher tries a session-owned `sp_getapplock` with a zero timeout in the source database (`LockKeeper::maintain` in [main.rs](publisher-rs/src/main.rs)). A second publisher on another host retries on every cycle and logs `lock.busy`. When the active host stops or the FCI fails over, SQL Server closes the session, releases the lock and the second publisher acquires it. The lab confirmed that a second publisher with its own state directory stays idle while the first holds the lock ([publisher results](publisher-results.md), "Second instance").
- **State.** Each table has `<table>.state.json` and `<table>.pending.parquet` in a local state directory, written through a temporary file, fsync and rename ([state.rs](publisher-rs/src/state.rs)). On one host this survives `kill -9` at every publication step.
- **Gap.** The state exists only on the disk of the active host. A publisher on another host finds the table folder in the landing zone without local state, so `init_state` in [worker.rs](publisher-rs/src/worker.rs) stops the table with "landing folder exists but there is no local state" and recovery needs a `reload`, which reseeds the table.

### What the shared state holds

Per table, the JSON document of the `State` struct: `committed_lsn`, `next_seq`, `phase`, `l0`, `snapshot_last_key`, `signature`, `ddl_count`, `stopped_reason` and the `pending` record. It is about 1 KB. The Parquet bytes of the batch in flight stay out of the shared state; [removing the pending file](#removing-the-local-pending-file) explains why they are no longer needed.

### Where to store it

| Store | Advantages | Drawbacks |
|---|---|---|
| **Table in a dedicated database `cdcpub` on the FCI instance** | Lives on the cluster disks and moves with failover; transactional writes; no new infrastructure; available exactly when the source is | The publisher login needs to write to `cdcpub`; adds a database to the customer instance |
| Azure Blob Storage or ADLS with conditional writes (ETag, `If-Match`) and a blob lease | Independent of SQL Server | New resource, network path and credentials |
| File in OneLake, in a separate lakehouse outside the landing zone | Uses the endpoint and identity the publisher already has | Unreadable while the capacity is paused; must stay outside the folders the replicator reads |

**Decision: a table in the `cdcpub` database on the FCI instance.** The publisher already depends on that instance, so the state adds no new point of failure. A database separate from the application database keeps publisher objects out of the customer schema; the `SIMPLE` recovery model is enough, because a lost state database means a reload of the tables.

### Schema and procedures

Created once on the FCI instance, in the `cdcpub` database:

```sql
CREATE SCHEMA cdcpub;
GO
CREATE TABLE cdcpub.lease (
    id           tinyint   NOT NULL PRIMARY KEY CHECK (id = 1),
    epoch        bigint    NOT NULL,
    owner        sysname   NOT NULL,
    acquired_utc datetime2 NOT NULL);
INSERT cdcpub.lease (id, epoch, owner, acquired_utc) VALUES (1, 0, N'', SYSUTCDATETIME());

CREATE TABLE cdcpub.table_state (
    table_name  sysname       NOT NULL PRIMARY KEY,
    rev         bigint        NOT NULL,
    epoch       bigint        NOT NULL,
    doc         nvarchar(max) NOT NULL,
    updated_utc datetime2     NOT NULL);
GO
CREATE OR ALTER PROCEDURE cdcpub.take_lease @owner sysname, @epoch bigint OUTPUT
AS
SET NOCOUNT ON; SET XACT_ABORT ON;
UPDATE cdcpub.lease
SET @epoch = epoch = epoch + 1, owner = @owner, acquired_utc = SYSUTCDATETIME()
WHERE id = 1;
GO
CREATE OR ALTER PROCEDURE cdcpub.save_state
    @table_name sysname, @epoch bigint, @expected_rev bigint, @doc nvarchar(max)
AS
SET NOCOUNT ON; SET XACT_ABORT ON;
BEGIN TRAN;
IF @epoch <> (SELECT epoch FROM cdcpub.lease WITH (HOLDLOCK) WHERE id = 1)
    THROW 51001, N'This publisher no longer holds the lease.', 1;
IF @expected_rev = 0
BEGIN
    IF EXISTS (SELECT 1 FROM cdcpub.table_state WITH (UPDLOCK, HOLDLOCK) WHERE table_name = @table_name)
        THROW 51002, N'The table state changed since it was read.', 1;
    INSERT cdcpub.table_state (table_name, rev, epoch, doc, updated_utc)
    VALUES (@table_name, 1, @epoch, @doc, SYSUTCDATETIME());
END
ELSE
BEGIN
    UPDATE cdcpub.table_state
    SET rev = rev + 1, epoch = @epoch, doc = @doc, updated_utc = SYSUTCDATETIME()
    WHERE table_name = @table_name AND rev = @expected_rev;
    IF @@ROWCOUNT = 0 THROW 51002, N'The table state changed since it was read.', 1;
END
COMMIT;
GO
CREATE OR ALTER PROCEDURE cdcpub.delete_state @table_name sysname, @epoch bigint
AS
SET NOCOUNT ON; SET XACT_ABORT ON;
BEGIN TRAN;
IF @epoch <> (SELECT epoch FROM cdcpub.lease WITH (HOLDLOCK) WHERE id = 1)
    THROW 51001, N'This publisher no longer holds the lease.', 1;
DELETE cdcpub.table_state WHERE table_name = @table_name;
COMMIT;
GO
```

The publisher login gets `SELECT` on `cdcpub.table_state` and `EXECUTE` on the three procedures, with no direct write permission on the tables. In the lab, this setup goes into [New-FciPublisher.ps1](New-FciPublisher.ps1), next to the creation of the publisher login.

### Fencing a former active publisher

A publisher can lose the lock while a worker is between its `lock_ok` check and a checkpoint write, for example after a network partition or a long pause. The epoch stops that worker from writing:

1. **Lease.** The lock connection, in the source database, takes the lease in the same batch as the application lock, so the epoch only advances for the lock holder:

   ```sql
   DECLARE @r int, @epoch bigint;
   EXEC @r = sp_getapplock @Resource = @resource, @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0;
   IF @r >= 0 EXEC cdcpub.cdcpub.take_lease @owner = @host, @epoch = @epoch OUTPUT;
   SELECT @r AS r, @epoch AS epoch;
   ```

   The publisher binds `@resource`, the existing lock name, and `@host`, and keeps the epoch in `Shared`. Workers drop their in-memory state when the lock is lost, as they do today, and read it again from `cdcpub` with the new epoch.
2. **State writes.** Every write goes through `cdcpub.save_state` or `cdcpub.delete_state` with the epoch and the revision read last. Error 51001 or 51002 means another publisher owns the table: the worker stops without writing and logs `lock.fenced`.
3. **Residual case.** A former active publisher can still rename a file in OneLake before its next state write is refused. The rename uses `If-None-Match`, so it never replaces a file. The new active publisher then finds a file with its sequence number and a different SHA-256, `verify` fails and the table stops with an explicit error. To narrow this window, the worker checks the epoch again immediately before the rename.

### Removing the local pending file

Today a batch goes through these steps:

1. Write `pending.parquet` and the `pending` record to the local state.
2. Upload `_stage_<seq>.parquet` to OneLake and rename it to `<seq>.parquet`.
3. Commit the checkpoint.

The local Parquet copy lets a restarted publisher upload the same bytes again. With shared state the `pending` record keeps `seq`, `sha256` and `through_lsn` or `last_key`, without the bytes, and recovery depends on the final file:

| `<seq>.parquet` in the landing zone | Action |
|---|---|
| Present, with the `sha256` property of the `pending` record | Commit the checkpoint from the `pending` record |
| Present, with a different `sha256` | Stop the table: another writer published this sequence number |
| Absent | Clear the `pending` record and continue from `committed_lsn`: the worker reads the same CDC range, or the same snapshot chunk from `snapshot_last_key`, and publishes a new file with the same sequence number. A leftover `_stage_<seq>.parquet` is overwritten, because `write_file` creates files with `PUT ?resource=file` |

This holds because the final file only appears through an atomic rename, so it is either complete or absent. Reading the range again needs it to be within the CDC retention, which the existing retention-gap check verifies. The same recovery applies to the local store, so `pending.parquet` can be removed from both.

### Takeover sequence

1. The active host stops. SQL Server closes its session when TCP keep-alive detects the dead connection (30 s by default, plus the retry interval) and releases the application lock.
2. The standby acquires the lock and the lease, and receives the next epoch.
3. Each worker reads its table row from `cdcpub.table_state`. If the row holds a `pending` record, the worker applies the recovery table above.
4. Workers resume publishing from `committed_lsn` with the same sequence numbers, on the same Open Mirroring item, without a reseed.

The takeover time to measure is step 1 plus one lock retry cycle; it is the value R3 calls the lease timeout.

### Code changes

| File | Change |
|---|---|
| [state.rs](publisher-rs/src/state.rs) | `StateStore` trait (`load`, `save` with the expected revision, `delete`) with `LocalStore`, the current behaviour, and `SqlStore`, which calls the procedures above. Remove `write_pending` and `read_pending` |
| [config.rs](publisher-rs/src/config.rs) | `publisher.state_store = "local" \| "sql"` and `publisher.state_database`, default `cdcpub` |
| [lock.rs](publisher-rs/src/lock.rs), [main.rs](publisher-rs/src/main.rs) | Lease taken in the application-lock batch; epoch stored in `Shared`; workers read the epoch before each write |
| [worker.rs](publisher-rs/src/worker.rs) | `init_state`, `prepare_and_publish`, `commit` and `recover_pending` use the store; recovery follows the table above; epoch check before the rename |
| `status`, `reload`, `resume` | Read and write the `cdcpub` row; `status.json` stays local, because it is diagnostic only |
| New command `migrate-state` | Copies the local state of each table to `cdcpub` once, after the publisher has stopped with no `pending` record |

The file lock on the state directory stays, to stop two processes on the same host.

### Tests

| Test | Pass condition |
|---|---|
| `kill -9` at `after_pending`, `after_stage`, `after_rename` and `after_commit` with `SqlStore` | Exact parity and a gap-free file sequence, as for R4 today |
| Loss of the active publisher host: deallocate its VM under the stress load | The standby resumes without a reload; exact parity; takeover time recorded |
| Network partition: block TCP 1433 from the active publisher in the middle of a batch | Its next state write fails with 51001; no duplicate or missing rows |
| Planned and unplanned FCI failovers with two publishers running | Same results as the single-publisher runs in [publisher results](publisher-results.md) |
| `migrate-state` on a running lab | The tables continue from the migrated checkpoints without a reload |

## Later steps

The remaining work follows the open and partial items of the [implementation status](publisher-requirements.md#implementation-status), in this order:

| Step | Requirements | Work |
|---|---|---|
| 2. Service and secrets | O1, S2, O5 | Run as a Windows service under a gMSA; SQL authentication secret from Azure Key Vault or Windows DPAPI instead of an environment variable |
| 3. Monitoring | O3, O4, V2 | Prometheus or OpenTelemetry metrics (throughput, backlog in LSN and seconds, latency, retries, phase per table); health endpoint for the service manager and the standby; warnings on backlog age against CDC retention and on `log_reuse_wait_desc = REPLICATION` |
| 4. Schema evolution | D2, D4 | Add a column by switching to a second capture instance at its start LSN, without a reload; retire the old instance |
| 5. Data coverage | T4, T5 | LOB columns beyond `max text repl size`, with a source re-read when an update image lacks them; key normalisation for case-insensitive collations and trailing spaces |
| 6. Scale and endurance | Performance targets, acceptance test 8 | Hundreds of tables with a global concurrency and memory limit (C4, C5); 72-hour soak test with periodic peaks and two failovers |
