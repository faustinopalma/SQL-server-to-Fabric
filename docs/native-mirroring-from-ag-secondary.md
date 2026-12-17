# Native mirroring from an AG secondary: setup and change path

Fabric mirroring of SQL Server 2016–2022 reads the CDC change tables of the source database. In an Always On availability group, those change tables exist on every replica: the capture job writes them on the primary, and the AG redo copies them to each secondary like any other data. A Fabric connection that points to the network name of a readable secondary therefore mirrors the database without reading the primary.

This page gives the setup procedure with the obstacles and solutions of each step, then follows one transaction from the primary to Fabric with the time measured at each hop. It is based on the [AG of two FCIs](../labs/nested/ag-fci.md) lab: AG `AG22` with the primary on FCI `SQL22\INST22` and the readable secondary on FCI `SQL22B\INST22B`, the on-premises data gateway cluster GW01/GW02 and SQL Server 2022. With standalone replicas the procedure is the same; only the network names change.

> **Support.** The configuration has two layers, and only the Fabric layer is outside Microsoft's support statement.
>
> - **SQL Server layer: documented.** CDC in an availability group, and reading change data from a readable secondary, are described in the SQL Server documentation. [Replication, change tracking, and change data capture with availability groups](https://learn.microsoft.com/sql/database-engine/availability-groups/windows/replicate-track-change-data-capture-always-on-availability), section *Redirecting the query load to a readable secondary replica*: "If an availability group is configured to support readable secondary replicas, change data can also be gathered from secondary nodes." The same page requires CDC to be configured on the primary replica and the capture and cleanup jobs to be created on each new primary, as in steps 2 and 3.
> - **Fabric layer: outside the support statement.** The [mirroring limitations](https://learn.microsoft.com/fabric/mirroring/sql-server-limitations) state that mirroring from SQL Server is supported only on a primary database of an availability group, and that failover cluster instances aren't currently supported. A mirror whose connection points to a secondary replica falls outside that statement; with FCI replicas, as in this lab, so does a mirror through the listener.
>
> The unsupported element is therefore the Fabric replicator reading from a secondary. It reads through the CDC functions that the SQL Server documentation describes for secondaries, and on a read-only secondary database it can't modify the source. If a mirror fault on this configuration must be reproduced on a supported one, the fallback is a new mirror through the listener, with a full initial snapshot.

## Steps, obstacles and solutions

| Step | Where | Obstacle when it is missing | Solution |
|---|---|---|---|
| 1 Check the scope | Source instance and tables | Tables without a primary key, or with unsupported key types, aren't offered | Add a primary key or a unique index; leave out tables with unsupported types |
| 2 Enable CDC | Primary, user database, `sysadmin` | Mirroring fails at start with error 22902; on the secondary CDC can't be enabled (error 22832 / 3906) | A `sysadmin` enables CDC on every table on the primary before the mirror is created |
| 3 CDC jobs | `msdb` of every replica | No capture after a failover; with both jobs active, capture runs only where the database is writable | Create the capture and cleanup jobs on every replica, with a primary-replica check in the job step |
| 4 Readable secondary | AG replica option | With `READ_ONLY`, the gateway gets error 978 and the mirror stalls silently | Set `SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL)` |
| 5 Login | Both instances, same SID | The database user is orphaned on the secondary; the login can't open the database | Create the login on the secondary with the SID of the primary login |
| 6 Network | Gateway members to the secondary | Connection creation fails (name resolution, port, firewall) | Every gateway member resolves the secondary network name and reaches its fixed port |
| 7 TLS | Secondary instance certificate | The mirror is created, then replicates nothing; table status `HybridDeliveryException` | Install a certificate for the secondary network name, issued by a root the gateway members trust |
| 8 Connection and mirror | Fabric portal | – | Server = secondary network name and port |
| 9 Freshness monitoring | Fabric and source | A stalled mirror keeps status `Running` and tables `Replicating` | Alert on the age of `lastSyncDateTime` or of a heartbeat row |

![Setup map: the numbered squares show where each step applies, on the primary, on the readable secondary, on the gateway and in Fabric](ag-secondary-0-setup.svg)

## Procedure

### 1. Check the scope

- SQL Server 2016, 2017, 2019 or 2022. SQL Server 2025 uses its change feed instead of CDC, and CDC must be off on the source database.
- A readable secondary needs Enterprise edition (Developer in the lab). Basic availability groups in Standard edition have no readable secondary.
- Every mirrored table needs a primary key on supported types, and none of the table features listed in the [limitations](https://learn.microsoft.com/fabric/mirroring/sql-server-limitations). The replicator's first query (`-- ListTables`) returns only eligible tables; the others don't appear in **Choose data**.
- Delayed transaction durability must be off on the database.

### 2. Enable CDC on the primary

Where: the primary replica, user database, as a member of `sysadmin`.

```sql
USE AgFciLab;
EXEC sys.sp_cdc_enable_db;

CREATE ROLE OrdersCdcReaders;   -- optional gating role
EXEC sys.sp_cdc_enable_table
     @source_schema = N'dbo', @source_name = N'Orders',
     @role_name = N'OrdersCdcReaders',
     @supports_net_changes = 1;
```

**Obstacle: CDC can't be enabled on the secondary.** The secondary database is read-only. On `SQL22B`:

```text
Msg 22832: Could not update the metadata that indicates table [dbo].[Orders] is enabled for Change Data Capture.
Msg 3906:  Failed to update database "AgFciLab" because the database is read-only.
```

The metadata, the change tables and the capture instance created on the primary reach the secondary through the AG, so this is the only place to enable CDC.

**Obstacle: error 22902 at mirror start.** If a table isn't tracked when mirroring starts, the replicator runs `sp_cdc_enable_db` and `sp_cdc_enable_table` itself (captured with Extended Events, see [What the replicator runs](#what-the-replicator-runs)). Against the secondary these statements can't succeed with any login. Against the primary they need `sysadmin`, otherwise error 22902 ([details and fix](mirroring-cdc-permissions.md)). Enable CDC on every table before creating the mirror.

**Obstacle: net changes are required.** The replicator reads with `cdc.fn_cdc_get_net_changes_<capture_instance>`, and its validation script stops with error 50102 if no capture instance of the table has `supports_net_changes = 1`. Net changes need a primary key or a unique index named in `@index_name`.

If you use a gating role, the Fabric login must be a member of it (step 5). With `@role_name = NULL`, any user with `SELECT` on the table reads its changes.

### 3. Create the CDC jobs on every replica

Where: `msdb` of each instance. The AG doesn't replicate `msdb`, and `sp_cdc_add_job` needs a writable database, so run it on each instance while it is primary: on the current primary now, on the other instance after a planned failover.

```sql
USE AgFciLab;
EXEC sys.sp_cdc_add_job @job_type = N'capture', @pollinginterval = 1;  -- default 5 s
EXEC sys.sp_cdc_add_job @job_type = N'cleanup';
```

Microsoft's guidance for CDC in an AG is to keep the jobs disabled on secondaries and enable them on the replica that becomes primary. The lab does this with a guard job on both instances, every 10 seconds, in `master`:

```sql
DECLARE @Db sysname = N'AgFciLab';
DECLARE @Capture uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = N'cdc.' + @Db + N'_capture');
DECLARE @Cleanup uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = N'cdc.' + @Db + N'_cleanup');
IF @Capture IS NULL RETURN;
DECLARE @Primary tinyint = ISNULL(sys.fn_hadr_is_primary_replica(@Db), 0);
DECLARE @Running bit = CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity
    WHERE session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions) AND job_id = @Capture
      AND start_execution_date IS NOT NULL AND stop_execution_date IS NULL) THEN 1 ELSE 0 END;
IF (SELECT enabled FROM msdb.dbo.sysjobs WHERE job_id = @Capture) <> @Primary
    EXEC msdb.dbo.sp_update_job @job_id = @Capture, @enabled = @Primary;
IF @Cleanup IS NOT NULL AND (SELECT enabled FROM msdb.dbo.sysjobs WHERE job_id = @Cleanup) <> @Primary
    EXEC msdb.dbo.sp_update_job @job_id = @Cleanup, @enabled = @Primary;
IF @Primary = 1 AND @Running = 0 EXEC msdb.dbo.sp_start_job @job_id = @Capture;
IF @Primary = 0 AND @Running = 1 EXEC msdb.dbo.sp_stop_job @job_id = @Capture;
```

No capture runs on the secondary: `sys.dm_cdc_log_scan_sessions` on `SQL22B` stayed empty while the mirror read it. The mirror reading the secondary depends on the capture job of the primary.

### 4. Make the secondary readable by the gateway

Where: the primary, AG definition, for the secondary replica.

```sql
ALTER AVAILABILITY GROUP AG22
MODIFY REPLICA ON N'SQL22B\INST22B'
WITH (SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL));
```

**Obstacle: `READ_ONLY` stalls the mirror without an error.** With `ALLOW_CONNECTIONS = READ_ONLY`, SQL Server accepts only connections with `ApplicationIntent=ReadOnly`. The Fabric SQL Server connection has no setting for the application intent. A test client on the lab network reproduced what the gateway gets:

| Connection to `SQL22B` | Result |
|---|---|
| `ApplicationIntent=ReadWrite`, `Database=AgFciLab` | Error 978: "The target database ('AgFciLab') is in an availability group and is currently accessible for connections when the application intent is set to read only…" |
| `ApplicationIntent=ReadWrite`, `Database=master`, then a query on `AgFciLab` | Error 978 |
| `ApplicationIntent=ReadOnly` | Connects and reads |

In the lab, the replica was switched to `READ_ONLY` with a workload running. The mirror's `lastSyncDateTime` stopped, while the mirror status stayed `Running`, both tables stayed `Replicating` and the table status had no error. After the switch back to `ALL`, the mirror resumed by itself within about 3 minutes and reached exact parity with the source.

Read-only routing through the listener doesn't help either: the gateway connection carries no read intent, so the listener sends it to the primary.

### 5. Create the login with the same SID on both instances

Where: the primary first, then the secondary.

```sql
-- Primary
CREATE LOGIN fabric_reader WITH PASSWORD = N'<password>', CHECK_POLICY = ON;
SELECT CONVERT(varchar(200), SUSER_SID(N'fabric_reader'), 1);   -- copy the SID
USE AgFciLab;
CREATE USER fabric_reader FOR LOGIN fabric_reader;
GRANT CONNECT, SELECT TO fabric_reader;
ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_reader;            -- if a gating role is used

-- Secondary
CREATE LOGIN fabric_reader WITH PASSWORD = N'<password>', SID = 0x<SID from the primary>, CHECK_POLICY = ON;
```

The database user and its permissions reach the secondary through the AG. The secondary only needs the login, with the SID the user is bound to. A login with a different SID can't use the database user on the secondary, and nothing can be fixed inside the read-only database. Windows logins have the domain SID on every instance and don't need this step.

The mirror doesn't need `sysadmin`, `db_owner` or `VIEW SERVER STATE` when CDC already exists ([permissions page](mirroring-cdc-permissions.md)).

### 6. Open the network path to the secondary

Where: DNS and firewalls between the gateway members and the secondary.

- Use the network name of the secondary instance and its fixed port: `SQL22B.onprem.test,14333` in the lab. For an FCI, that is the FCI network name, which follows the instance to the owner node. Node names would break at the next FCI failover.
- The listener name doesn't work for this purpose (step 4).
- Every member of the gateway cluster must resolve the name and reach the port. The [connection error map](../labs/nested/results.md#test-8-connection-creation-through-the-on-premises-gateway) lists the messages for each failure.

### 7. Give the secondary a certificate the gateway trusts

Where: the secondary instance, and the trusted root store of each gateway member.

The connection test doesn't validate the server certificate, so a connection with `Encrypted` passes the test against an untrusted certificate. Replication then fails on every read: the mirror stays `Running` with no rows, and the table status reports `HybridDeliveryException`, "The certificate chain was issued by an authority that is not trusted", retried about every 10 minutes ([test 8](../labs/nested/results.md#test-8-connection-creation-through-the-on-premises-gateway)). The certificate must cover the name used in the connection, `SQL22B.onprem.test` in the lab; on an FCI, install it on every node of the secondary FCI.

### 8. Create the connection and the mirrored database

Where: Fabric portal, workspace on a Fabric capacity.

1. **New item** > **Mirrored SQL Server database**.
2. New connection: server `SQL22B.onprem.test,14333`, database `AgFciLab`, the on-premises data gateway cluster, **Basic** authentication with `fabric_reader`, encryption **Encrypted**.
3. **Choose data**: select the CDC-enabled tables.
4. **Create mirrored database**. The status becomes `Running`, and the tables move from `Snapshotting` (`SELECT * FROM` each table on the secondary) to `Replicating`.

The server of a connection is fixed. After an AG failover the mirror keeps reading `SQL22B`, which is then the primary.

### 9. Monitor freshness

Where: the Fabric REST API, or the SQL analytics endpoint compared with the source.

The mirror status and table status stayed `Running` and `Replicating` in every stall seen in the lab: `READ_ONLY` secondary, failed secondary copy, untrusted certificate and the restart after a cold host stop. Watch the age of the data instead:

```powershell
az rest --method post --resource https://api.fabric.microsoft.com `
  --url "https://api.fabric.microsoft.com/v1/workspaces/<workspaceId>/mirroredDatabases/<mirrorId>/getTablesMirroringStatus"
```

Alert when `lastSyncDateTime` of a table that changes on the source is older than a few minutes, or compare a heartbeat row (updated by a job on the primary every minute) between the source and the SQL analytics endpoint.

## How a change reaches Fabric

The sequence below follows one transaction `T1` that inserts a row into `dbo.Orders` and `dbo.LoadEvents` on the primary. The times come from a probe on the lab network that committed a change and timed, with one stopwatch, when it became visible at each point. The end-to-end time comes from the lab watcher, which reads `dbo.LoadEvents` through the SQL analytics endpoint.

![The journey of one change: commit on the primary, AG log stream, capture on the primary, CDC rows to the secondary, gateway read, Fabric](ag-secondary-1-journey.svg)

| Hop | What happens | Measured after commit |
|---|---|---|
| 1 | Commit with synchronous commit: the log block is hardened on both replicas | p50 7–8 ms |
| 2 | Redo on the secondary makes the row readable | p50 55–180 ms (3 runs) |
| 3 | The capture job on the primary writes the change rows | p50 0.8 s (0.08–1.2 s, polling 1 s) |
| 4 | The change rows reach the secondary through the AG | p50 1.1 s (1.05–1.25 s) |
| 5 | The replicator reads the net changes through the gateway | Next poll, 0–30 s |
| 6 | The mirroring service merges the rows into Delta in OneLake | p50 56 s end to end |

### Hop 1: commit

![Sequence diagram of a synchronous commit: the log block is flushed locally and sent to the secondary; the commit returns after the secondary hardens it](ag-secondary-2-commit.svg)

`T1` writes its log records into the log buffer of the primary. At commit, the log block is flushed to the primary log file and, in parallel, the AG transport sends the same block to the secondary, which writes it to its own log file and acknowledges. With synchronous commit, the commit returns to the application only after that acknowledgement. The secondary log holds the same bytes with the same LSNs as the primary log.

The records of CDC-tracked tables can't be truncated from the log until capture has read them (`log_reuse_wait_desc = REPLICATION`).

### Hop 2: redo on the secondary

![Redo on the secondary: log file, redo queue, redo thread, data pages; readers use snapshot isolation; the database is read-only](ag-secondary-3-redo.svg)

On the secondary, the hardened log enters the redo queue (`redo_queue_size` in `sys.dm_hadr_database_replica_states`). The redo thread applies each record, in LSN order, to the page it describes. Queries on a readable secondary run under snapshot isolation, so they never block redo and see only committed transactions. The row of `T1` was readable on `SQL22B` 55–180 ms after the commit.

At this point the change tables on the secondary don't yet contain `T1`: capture hasn't run.

### Hop 3: capture on the primary

![CDC capture: the capture job scans the log up to the AG hardened boundary and writes change rows and lsn_time_mapping in its own transaction](ag-secondary-4-capture.svg)

The capture job (`cdc.AgFciLab_capture`, SQL Server Agent) runs `sp_cdc_scan` in a loop. Each scan reads the log from the last scanned LSN, takes up to `maxtrans` (500) committed transactions that touch tracked tables, and writes one row per change into the change table (`cdc.dbo_Orders_CT`) and one row per transaction into `cdc.lsn_time_mapping`, in a new transaction `T2`. An update produces two rows, before (`__$operation = 3`) and after (`4`). After `maxscans` (10) scans, or a scan with nothing to do, the job waits `pollinginterval`: 1 s in the lab, 5 s by default.

In an AG, capture reads only log that every synchronous secondary has hardened, so that a failover never exposes changes the new primary lacks. If a synchronous secondary stops synchronizing, capture stops for every reader, the mirror of the primary included ([details](ag-vs-fci.md#cdc-capture-waits-for-every-synchronous-secondary)).

The cleanup job deletes change rows older than the retention (4,320 minutes by default) and raises the lowest LSN available, `fn_cdc_get_min_lsn`.

### Hop 4: the change rows travel to the secondary

![Transaction T2 written by capture on the primary is shipped and redone on the secondary like any other transaction](ag-secondary-5-cdc-to-secondary.svg)

`T2` is an ordinary logged transaction. Hops 1 and 2 repeat for it: the AG hardens it on the secondary and redo applies it to `cdc.dbo_Orders_CT` and `cdc.lsn_time_mapping` there. `__$start_lsn` in the change rows is the commit LSN of `T1`, identical on both replicas, and `fn_cdc_get_max_lsn()` on the secondary moves to it once `T2` is redone. The CDC functions only read tables, so they work on the read-only database.

The CDC rows of `T1` were readable on the secondary 1.05–1.25 s after the commit. In the probe, a second write committed 0.7–0.9 s after the first became visible on the secondary at the same moment as the CDC rows of the first.

### Hop 5: the replicator reads the secondary

![The replicator cycle: connect, validate, size the batch, read net changes with a row marker, hand over](ag-secondary-6-replicator.svg)

About every 30 seconds per table, the replicator opens a new connection through the gateway as `fabric_reader`, runs a validation script, and reads the net changes since its last LSN. `fn_cdc_get_net_changes_<capture_instance>` returns one row per key with its final state in the window: a row inserted and updated within the same window arrives as one insert with the final values. The `__rowMarker__` column (0 insert, 1 update, 2 delete) uses the values of the Open Mirroring format.

### Hop 6: Fabric

![The mirroring service merges the rows into a Delta table in OneLake; timeline of one change from commit to Fabric](ag-secondary-7-fabric.svg)

The rows go through the gateway to the Fabric mirroring service, which applies inserts, updates and deletes by primary key to the Delta table in OneLake, stores the new last LSN, and the SQL analytics endpoint shows the result.

In the measured run (1,500 changes at 5 per second, both mirrors restarted the same morning), the mirror reading the secondary had p50 56 s, p95 81 s, max 96 s from commit to the SQL analytics endpoint, and the mirror reading the primary through the listener p50 42 s, p95 74 s, max 88 s. In the 10-minute baseline the order was reversed (53 s secondary, 55 s listener). Hops 1–4 take about a second; the rest is the poll cycle and the Fabric apply, which are the same on both paths.

## What the replicator runs

Extended Events on `SQL22B` captured the statements of the applications `Data Integration-<id>` and `Mashup Engine (TridentReplicator)` from host GW01, login `fabric_reader`.

At mirror start:

1. `-- ListTables`: tables eligible for mirroring.
2. Version check.
3. `-- EnableCdcForDatabase`: `IF NOT EXISTS (...) EXEC sys.sp_cdc_enable_db`.
4. `-- GetTableStatsAndEnableCdc (ADMS)`: if the table isn't tracked, `sp_cdc_enable_table @supports_net_changes = 1, @role_name = NULL`, retried with capture instance `fabric_mirror_<schema>_<table>` if the default name is taken; then waits up to 60 s for the capture instance to have a minimum and maximum LSN (else error 50002).
5. Snapshot: `SELECT * FROM` the table.
6. Server UTC time.

Every cycle, on a new connection, the incremental validation script:

| Check | Error when it fails |
|---|---|
| `sp_cdc_help_change_data_capture` returns a capture instance with net changes | 50102 |
| `sp_cdc_get_ddl_history` has no DDL other than `DROP COLUMN` since the capture instance was created | 50103 |
| The last LSN of the mirror is between `fn_cdc_get_min_lsn(<ci>)` and `fn_cdc_get_max_lsn()` | 50104, "checkpoint.json LSN value outside…" |

It then sets `from = fn_cdc_increment_lsn(<last LSN>)` and `to = fn_cdc_get_max_lsn()`, counts the distinct keys changed in between and, if any, reads them:

```sql
SELECT [OrderId], [Status], [Amount],
  CASE net.__$operation WHEN 2 THEN 0 WHEN 4 THEN 1 WHEN 1 THEN 2 END AS [__rowMarker__]
FROM [cdc].[fn_cdc_get_net_changes_dbo_Orders](@from, @to, 'all') AS net;
```

## Operations

| Event | Effect on the mirror reading the secondary | Action |
|---|---|---|
| Secondary set to `READ_ONLY` | Error 978 on every read; status stays `Running`, `lastSyncDateTime` stops | Set `ALLOW_CONNECTIONS = ALL`; the mirror resumed alone in about 3 minutes |
| Secondary copy `NOT SYNCHRONIZING` (error 9004 after a move of the secondary FCI, twice in the lab) | No data; status stays `Running`. Capture on the primary stops too, so the listener mirror also stops | Remove the replica from the AG or make it asynchronous with trace flag 1448, then [reseed](../labs/nested/ag-fci.md#reseed-the-secondary-copy) |
| After the reseed | The mirror stayed silent until the next AG failover in one run | Check freshness; stop and start the mirror |
| Planned move of the secondary FCI between its nodes | Latency up to 143 s during the move, no intervention | None |
| AG failover | The secondary becomes primary; the mirror keeps reading the same instance, now primary. LSNs are the same on both replicas, so its position stays valid | None; fail back to read a secondary again |
| Host or instance cold stop, Fabric capacity resumed | Mirrors `Paused` after a capacity pause; after one cold stop a mirror stayed `Running` with `lastSyncDateTime` frozen | `startMirroring`; for the frozen case `stopMirroring`, then `startMirroring` |
| Mirror stopped longer than the CDC retention | Error 50104 | Restart the mirror (new snapshot), or raise the retention with `sp_cdc_change_job @job_type = N'cleanup', @retention = <minutes>` |
| Schema change on a mirrored table | Error 50103 | Disable and re-enable CDC on the table as the error message shows; the table restarts with a new snapshot |
| Untrusted certificate on the secondary | `HybridDeliveryException`, status `Running` | Trust the issuer on every gateway member |

## Lab evidence

- Build, topology and fault runs: [AG of two FCIs](../labs/nested/ag-fci.md).
- CDC on AG and FCI: [AG and FCI compared](ag-vs-fci.md#cdc-and-fabric-mirroring).
- Error 22902 and CDC permissions: [mirroring-cdc-permissions.md](mirroring-cdc-permissions.md).
- Gateway connection errors and certificates: [nested lab results, test 8](../labs/nested/results.md#test-8-connection-creation-through-the-on-premises-gateway).
