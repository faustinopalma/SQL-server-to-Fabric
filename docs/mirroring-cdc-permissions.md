# Error 22902 when mirroring starts: CDC and `sysadmin` on SQL Server 2016–2022

Mirroring from SQL Server 2016–2022 can fail right after the portal wizard has created the mirrored database, with this error in the replication status:

```text
Code: AuthenticationError, Type: UserError, Message: 1. A database operation failed with the following error:
'Caller is not authorized to initiate the requested action. Sysadmin privileges are required.'
2. Caller is not authorized to initiate the requested action. Sysadmin privileges are required.,
SqlErrorNumber=22902, Class=16, State=1, ErrorCode: AuthenticationError ArtifactId: <mirrored database id>
```

The gateway, the connection and the wizard are working at this point. The error comes from SQL Server permissions for change data capture (CDC), and a DBA fixes it on the source instance.

![The wizard passes with a read-only login; at replication start Fabric needs CDC already enabled, or a sysadmin login to enable it](cdc-permissions-flow.svg)

## Why it happens

On SQL Server 2016–2022, Fabric mirroring reads changes from CDC. The wizard steps don't need CDC:

- the connection test checks only the network path through the gateway and the login;
- **Choose data** lists the tables with `SELECT` permission;
- **Create mirrored database** creates the item in the workspace and gives it an id, which appears as `ArtifactId` in the error.

When replication starts, the mirroring engine checks CDC on the database and on each selected table. If CDC is missing, Fabric runs `sys.sp_cdc_enable_db`, which only a member of the `sysadmin` server role can run. SQL Server rejects the call from any other login with error 22902, and the mirror stops.

A login that already serves Data Factory pipelines usually has `db_datareader` or `SELECT` only. It passes every wizard step and then fails at this point.

## When it occurs

The error needs all three conditions:

| Condition | Error 22902 |
|---|---|
| SQL Server 2016, 2017, 2019 or 2022 | Yes. SQL Server 2025 doesn't use CDC for mirroring and needs different permissions, listed below |
| CDC not enabled on the database, or on one of the selected tables | Yes. With CDC already enabled, no `sysadmin` is needed |
| The login of the Fabric connection isn't a member of `sysadmin` | Yes. A `sysadmin` login enables CDC itself |

SQL Server 2025 uses its change feed and Azure Arc instead of CDC, and CDC must be off on the source database. The Fabric login needs `SELECT`, `ALTER ANY EXTERNAL MIRROR`, `VIEW DATABASE PERFORMANCE STATE` and `VIEW DATABASE SECURITY STATE` in the user database ([tutorial](https://learn.microsoft.com/fabric/mirroring/sql-server-tutorial)). Azure SQL Database and Azure SQL Managed Instance follow their own setup.

## Check the source

Run on the source instance, in the `master` database, with the login name of the Fabric connection:

```sql
SELECT IS_SRVROLEMEMBER('sysadmin', '<fabric_login>') AS is_sysadmin;
SELECT name, is_cdc_enabled FROM sys.databases WHERE name = '<database>';
SELECT servicename, status_desc FROM sys.dm_server_services;  -- SQL Server Agent must be Running
```

Then, in the source database, list the tables that have CDC:

```sql
SELECT s.name AS schema_name, t.name AS table_name, t.is_tracked_by_cdc
FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
ORDER BY s.name, t.name;
```

`is_sysadmin = 0` with `is_cdc_enabled = 0`, or a selected table with `is_tracked_by_cdc = 0`, explains the error.

## Fix

### Option 1: a DBA enables CDC (recommended)

The Fabric login keeps read permissions only.

1. A member of `sysadmin` runs on the source instance:

   ```sql
   USE <database>;
   EXEC sys.sp_cdc_enable_db;
   ```

2. In the same database, for each table to mirror (`db_owner` is enough for this step):

   ```sql
   EXEC sys.sp_cdc_enable_table
        @source_schema = N'dbo',
        @source_name   = N'<table>',
        @role_name     = NULL;
   ```

3. The Fabric login needs `CONNECT SQL` on the instance and `CONNECT` and `SELECT` on the database:

   ```sql
   USE <database>;
   CREATE USER [<fabric_user>] FOR LOGIN [<fabric_login>];  -- if the user doesn't exist
   GRANT CONNECT, SELECT TO [<fabric_user>];
   ```

### Option 2: `sysadmin` for the Fabric login while mirroring starts

```sql
USE master;
ALTER SERVER ROLE [sysadmin] ADD MEMBER [<fabric_login>];
-- start replication in Fabric and wait until every table shows Replicating
ALTER SERVER ROLE [sysadmin] DROP MEMBER [<fabric_login>];
```

After the role is removed, tables added to the mirror later need the role again, or CDC enabled by a DBA.

### Start replication again

The mirrored database created by the wizard stays in the workspace, so it doesn't need to be recreated:

1. In the Fabric workspace, open the mirrored database.
2. Select **Start replication**. If the ribbon shows **Stop replication**, select it first, then **Start replication**.
3. Open **Monitor replication**: the status moves from `Starting` to `Running` and each table to `Replicating` with its row count.

Every start reseeds the selected tables from a full snapshot, so restart once, after CDC is in place.

If the item was deleted, run the wizard again (**New item** > **Mirrored SQL Server database**), reuse the existing connection, and select the tables that have CDC.

## Before enabling CDC

These [limitations](https://learn.microsoft.com/fabric/mirroring/sql-server-limitations) stop a table even after CDC is enabled:

- **Primary key.** On SQL Server 2016–2022, a table without a primary key can't be mirrored. A unique index doesn't replace the constraint. List the tables without one:

  ```sql
  SELECT s.name AS schema_name, t.name AS table_name
  FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
  WHERE OBJECTPROPERTY(t.object_id, 'TableHasPrimaryKey') = 0;
  ```

- **Schema changes.** A DDL change on a mirrored table stops mirroring for that table with the message "definition has changed since CDC was enabled". The fix is `sys.sp_cdc_disable_table` and `sys.sp_cdc_enable_table` on that table, which reseeds it. Plan application releases that alter the schema accordingly.
- **Data types.** Columns of type `xml`, `text`, `ntext`, `image`, `timestamp`/`rowversion`, `sql_variant`, `hierarchyid`, `geometry`, `geography`, CLR and user-defined types aren't replicated. A table whose primary key uses an unsupported type can't be mirrored.
- **Topology.** In an availability group only the primary database can be mirrored. A failover cluster instance is listed as unsupported; the [FCI labs](../README.md#key-result-mirroring-worked-on-the-fci-throughout-every-test) document how it behaved.

CDC also has an operating cost on the source:

- SQL Server Agent runs a capture job and a cleanup job for each CDC-enabled database, and must stay running. On a failover cluster instance the Agent belongs to the SQL Server role and moves with it.
- The transaction log can't be truncated past changes that the capture job hasn't read yet. Watch log growth during the first days, especially on tables with heavy writes.
- The change tables grow in the source database until the cleanup job removes rows past the retention, three days by default. With mirroring running, a shorter retention keeps them small: the [stress results](../labs/stress/stress-results.md#cleaning-the-change-tables) show the effect of 60 million change rows on a shared disk.
- Enable CDC only on the tables that Fabric needs, at a time of low load.

## Lab evidence

The [nested lab](../labs/nested/results.md#test-9-a-login-that-works-for-pipelines-on-a-database-without-cdc) reproduced the error on SQL Server 2022 through an on-premises data gateway cluster, with a login holding `db_datareader` only and CDC off:

| Run | Result |
|---|---|
| Portal wizard: connection, Choose data, Create mirrored database | All steps passed and the item was created; replication failed at start with error 22902, shown in the replication status |
| Same conditions through the REST API | `Starting` for about 80 s, then `Stopped` with error 22902 |
| A DBA enabled CDC on the database and the table; same login; replication started again | `Running`, table `Replicating`, all rows replicated |

Not tested: a login with `db_owner` on a database where CDC is enabled at database level only. `sys.sp_cdc_enable_table` needs `db_owner`, so Fabric could in principle enable CDC on the remaining tables itself; until that is verified, enable CDC on every selected table.
