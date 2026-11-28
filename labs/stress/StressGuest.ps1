param($Action, $Config, [string]$Server, [string]$Database, [string[]]$Instances)

# Shared stress-test phases for the AG and FCI labs. $Server is the listener or virtual name; $Instances are the
# SQL Server instances that can host the writable database (both AG replicas, or the FCI virtual name).
$ErrorActionPreference = 'Stop'

function Invoke-StressSql {
    param([string]$Target, [string]$Query, [hashtable]$Parameters = @{}, [string]$Catalog = 'master', [int]$Timeout = 300)
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
        'Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=15;Pooling=False')
    $builder['Data Source'] = $Target
    $builder['Initial Catalog'] = $Catalog
    $builder['Application Name'] = 'StressLabSetup'
    $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
    try {
        $connection.Open()
        $cmd = $connection.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $Timeout
        foreach ($key in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue("@$key", $Parameters[$key]) }
        $table = [Data.DataTable]::new()
        $reader = $cmd.ExecuteReader()
        try { if ($reader.FieldCount -gt 0) { $table.Load($reader) } } finally { $reader.Dispose() }
        , $table
    } finally { $connection.Dispose() }
}

switch ($Action) {
    Setup {
        foreach ($instance in $Instances) {
            (Invoke-StressSql $instance $Config.logBackupSql @{ Db = $Database }) | Format-Table -AutoSize | Out-String -Width 200
        }
        foreach ($batch in ($Config.stressSql -split '(?im)^\s*GO\s*$')) {
            if ($batch.Trim()) { $null = Invoke-StressSql $Server $batch -Catalog $Database }
        }
        (Invoke-StressSql $Server @'
SELECT CONVERT(varchar(64), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS Node,
       (SELECT COUNT(*) FROM sys.procedures WHERE name IN (N'ApplyOrderBatch', N'ApplyLargeUpdate')) AS Procedures,
       (SELECT COUNT(*) FROM dbo.Orders) AS Orders, (SELECT MAX(OrderId) FROM dbo.Orders) AS MaxOrderId,
       (SELECT CONVERT(decimal(10,1), total_log_size_in_bytes / 1048576.0) FROM sys.dm_db_log_space_usage) AS LogMb,
       (SELECT CONVERT(decimal(5,1), used_log_space_in_percent) FROM sys.dm_db_log_space_usage) AS LogUsedPct,
       (SELECT log_reuse_wait_desc FROM sys.databases WHERE database_id = DB_ID()) AS LogReuseWait,
       (SELECT TOP (1) CONVERT(decimal(10,1), available_bytes / 1073741824.0) FROM sys.database_files AS f
          CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) WHERE f.type = 1) AS LogVolumeFreeGb
'@ -Catalog $Database) | Format-List | Out-String
    }
    Run {
        Add-Type -TypeDefinition $Config.stressSource -ReferencedAssemblies System.Data, System.Core, System.Xml
        $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
            'Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=5;Max Pool Size=200')
        $builder['Data Source'] = $Server
        $builder['Initial Catalog'] = $Database
        $builder['Application Name'] = 'StressLab'
        # Each run starts above every order already written, so a run never touches another run's rows.
        $max = (Invoke-StressSql $Server 'SELECT ISNULL(MAX(OrderId), 0) AS M FROM dbo.Orders' -Catalog $Database).Rows[0].M
        $next = [int]([math]::Ceiling(([double]$max + 1) / 1000000) * 1000000 + 1000000)
        $steps = @($Config.stressSteps)
        $results = @()
        foreach ($streams in $steps) {
            $o = [StressLab.Options]::new()
            $o.ConnectionString = $builder.ConnectionString
            $o.Streams = [int]$streams
            $o.RowsPerTransaction = [int]$Config.stressRows
            $o.TransactionsPerSecond = [double]$Config.stressTps
            $o.Seconds = [int]$Config.stressSeconds
            $o.FirstOrderId = $next
            # Room for the offered rate with 50% margin; closed-loop steps assume at most 4,000 rows/s per stream.
            $perStream = if ($o.TransactionsPerSecond -gt 0) { $o.TransactionsPerSecond / $o.Streams * $o.RowsPerTransaction * 1.5 } else { 4000 }
            $o.StreamSpan = [int]([math]::Ceiling(($perStream * ($o.Seconds + 60) + 4 * $o.RowsPerTransaction) / 100000) * 100000)
            if ([double]$next + [double]$o.StreamSpan * $o.Streams -gt 2000000000) { throw 'OrderId range exhausted.' }
            $o.LargeUpdateAtSeconds = [int]$Config.largeAtSeconds
            $o.LargeFromOrderId = [int]$Config.largeFrom
            $o.LargeToOrderId = [int]$Config.largeTo
            $o.OutputPrefix = "C:\StressLab\$($Config.stressLabel)-s$streams"
            $r = [StressLab.Runner]::Run($o)
            $results += $r
            $next += $o.StreamSpan * $o.Streams
            if ($r.ContainsKey('error')) { break }
            if ($steps.Count -gt 1) { Start-Sleep -Seconds 15 }
        }
        if ($steps.Count -eq 1) {
            $r = $results[0]
            $summary = [ordered]@{}
            foreach ($key in $r.Keys) { if ($key -ne 'timeline') { $summary[$key] = $r[$key] } }
            'STRESS ' + ($summary | ConvertTo-Json -Compress -Depth 4)
            'TIMELINE t tps p95ms sqlCpu cdcLagS logUsedPct sendKb/redoKb node'
            $r['timeline']
        } else {
            # Calibration: one line per step to stay within the Run Command output limit.
            foreach ($r in $results) {
                $metrics = (($r['server'] -split '; ') |
                    Where-Object { $_ -match '^(sqlCpu|iops|ioMBps|logMBps|logWriteMs|writelogMs|syncCommitMs|cdcLagS|dcCpu|logUsedPct)' }) -join '; '
                $err = if ($r.ContainsKey('error')) { " ERROR=$($r['error'])" } else { '' }
                'STEP streams={0} tps={1} rowChanges/s={2} {3} retries={4} {5}{6}' -f $r['streams'], $r['tps'],
                    $r['rowChangesPerSec'], $r['latencyMs'], $r['retries'], $metrics, $err
            }
        }
    }
}
