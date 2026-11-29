# FCI lab: SQL Server CDC → Fabric Open Mirroring

This Windows publisher reads CDC for only `dbo.Orders` and writes to an existing
Open mirrored database. It neither creates resources nor starts Fabric mirroring.
Use a dedicated synthetic source and one publisher/checkpoint per destination.

This Python prototype was the first stage of the [Rust publisher](../publisher-rs/README.md), which loads tables
while writers run, publishes every CDC-enabled table and was tested under failures in the FCI lab
([results](../publisher-results.md)).

## Requirements

- Python 3.11+ (locally tested on Windows with 3.13), `pyodbc`, and `pyarrow`.
- Microsoft ODBC Driver 18 for SQL Server and a Windows identity that can connect
  over the **FCI virtual SQL name**. For the seed fence example, also install
  `sqlcmd`; the publisher itself doesn't call it.
- The source database has CDC enabled, the CDC capture job is running in SQL
  Server Agent, and `dbo.Orders` has capture instance `dbo_Orders` with all
  three columns captured: `OrderId INT PRIMARY KEY`, `Status VARCHAR(20)`,
  `Amount DECIMAL(12,2)`, all `NOT NULL`. Keep schema and capture instance unchanged.
- The publisher identity needs `SELECT` on `dbo.Orders` and
  `cdc.dbo_Orders_CT`, and membership in the CDC gating role if configured. The
  documented capture-table layout is read directly because the enumeration
  function doesn't expose `__$command_id` for ordering changes within a transaction.
  Use a separate source writer with `INSERT` and `DELETE` on `dbo.Orders` for the
  seed fence if you separate SQL identities.
- A Fabric Open mirrored database in an active capacity with schema support, and
  a Fabric identity with read/write access to its landing zone. Use both GUIDs
  from the workspace/item URLs. Existing folder names and named URLs aren't
  inferred; a new seed requires no existing `dbo.schema/Orders` landing folder.

From the repository root in PowerShell:

```powershell
Set-Location .\labs\fci\publisher
py -3 -m venv .venv
$python = '.\.venv\Scripts\python.exe'
& $python -m pip install -r .\requirements.txt
& $python -B -m unittest -v test_publisher
```

## Initialize and run

Set the connection values and acquire a short-lived OneLake bearer token with
the **Storage** audience. The example uses an existing Azure CLI login for the
same tenant as Fabric. Do not echo the token, store it in a file, or pass it as a
command argument. Refresh it in the current shell when it expires.

```powershell
$server = 'FCISQL'
$database = 'FciMirrorLab'
$landing = 'https://onelake.dfs.fabric.microsoft.com/<workspace-guid>/<item-guid>/Files/LandingZone'
$state = '.\state\orders.sqlite'
$common = @('--sql-server', $server, '--database', $database,
            '--landing-zone', $landing, '--state', $state)
$env:ONELAKE_ACCESS_TOKEN = az account get-access-token --resource https://storage.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or -not $env:ONELAKE_ACCESS_TOKEN) { throw 'Storage token unavailable' }
```

1. **Stop all `dbo.Orders` writers and wait for open writer transactions to
   commit or roll back.** Reserve `OrderId = -2147483648` for the fence; it must
   not exist in source data. Commit the fence below while ordinary writers stay
   stopped. It inserts and deletes a unique marker in one transaction, proving
   that CDC has scanned through that commit without leaving a row in the table.

   ```powershell
   $fence = [Guid]::NewGuid().ToString('N').Substring(0,20)
   sqlcmd -S $server -d $database -E -b -v "Fence=$fence" -i .\seed-fence.sql
   if ($LASTEXITCODE -ne 0) { throw 'Seed fence failed' }
   & $python .\publisher.py seed @common --seed-fence $fence
   ```

2. If the fence hasn't been captured, keep writers stopped and retry **only**
   `publisher.py seed` with the same fence. The seed checks the fence is the
   latest retained Orders transaction and locks `dbo.Orders` against writes
   while reading its snapshot. The operator must enforce quiescence from before
   the fence until seed succeeds: the program can't detect a concurrent write
   that CDC hasn't captured yet. If quiescence is broken before any seed is
   staged, quiesce again and create a fresh fence. If seed was already staged
   but the process died, rerun with the original state to complete it.
3. Resume writers after a successful seed. Start mirroring in the Fabric UI if
   it is not already running. Call the publisher periodically on the same host
   and disk (or manually after lab changes and FCI failover):

   ```powershell
   & $python .\publisher.py run-once @common
   ```

   A call handles at most one file; the default limit is **10,000** snapshot
   rows or raw CDC records. `--max-rows` can raise it to 100,000. It won't
   advance past an incomplete transaction or emit a sequence number for an
   empty change window. Use normal-length poll intervals (e.g. 15 seconds),
   and ensure SQL CDC retention exceeds expected downtime. ODBC encrypts and
   validates the SQL certificate by default. If required for a disposable FCI
   with a self-signed SQL certificate, explicitly add
   `--trust-server-certificate` to `$common` (and `-C` to `sqlcmd`).
4. Remove the bearer token from the shell when finished:

   ```powershell
   Remove-Item Env:\ONELAKE_ACCESS_TOKEN
   ```

## Recovery and verification

The destination is `<landing-zone>/dbo.schema/Orders`. The publisher first
publishes `_metadata.json` (`OrderId` key) and then
`00000000000000000001.parquet` (typed snapshot, no marker). Subsequent
contiguous files end with `__rowMarker__`: `0` insert, `1` update, `2` delete.
A key change is a delete of the previous key followed by an insert of the new
key. Fabric replication is asynchronous; use its replication status and SQL
analytics endpoint to verify the result separately from publisher success.

On a local NTFS disk, SQLite persists the pending LSN, sequence, and exact
Parquet bytes **before** OneLake publication. The publisher stages a private-to-
ingestion underscore-prefixed file, flushes and verifies it, and conditionally
renames it to its immutable final filename. The committed LSN/sequence moves
only after the final bytes are verified. The checkpoint may contain synthetic
row data; protect its directory with NTFS permissions. Keep it across FCI
failovers, don't store it on a network share, don't restore an out-of-date
copy, and don't run other writers against this landing table.

To exercise retry in the live lab with captured new changes:

```powershell
& $python .\publisher.py run-once @common --crash-after-publish
# With a batch present: exits 75 after final file upload, before the checkpoint.
& $python .\publisher.py run-once @common
```

Retry with the same state and target. If a batch is pending, the next call
first completes that batch without reading SQL. If the final path is present
with matching bytes, the publisher advances locally without changing the
remote file. A file with different bytes, a regressed CDC maximum, or a
retention gap stops the publisher. Investigate before continuing; for a genuine
gap, rebuild the table with a fresh seed and state after removing the previous
landing folder, or use a new Open mirrored database. Never delete just the
local state to recover an existing stream.

Microsoft references: [landing-zone contract][format],
[atomic publication and recovery][publish], [OneLake authentication][access],
[ADLS conditional rename][rename], [CDC capture table][cdc],
[CDC validity window][minimum].

[format]: https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-landing-zone-format
[publish]: https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-best-practices
[access]: https://learn.microsoft.com/en-us/fabric/onelake/onelake-access-api
[rename]: https://learn.microsoft.com/en-us/rest/api/storageservices/datalakestoragegen2/path/create
[cdc]: https://learn.microsoft.com/en-us/sql/relational-databases/system-tables/cdc-capture-instance-ct-transact-sql
[minimum]: https://learn.microsoft.com/en-us/sql/relational-databases/system-functions/sys-fn-cdc-get-min-lsn-transact-sql
