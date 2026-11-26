[CmdletBinding()]
param(
    [ValidateRange(1, 200)][int]$Cycles = 10,
    [ValidateRange(100, 10000)][int]$PollMilliseconds = 1000,
    [ValidateRange(5, 600)][int]$TimeoutSeconds = 120,
    [string]$FabricEndpoint,
    [string]$MirrorName,
    [securestring]$FabricToken,
    [securestring]$MirrorPassword,
    [ValidateRange(1, 60)][int]$CdcPollingSeconds,
    [switch]$RepairNetChanges,
    [switch]$Initialize
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data
function Invoke-Query($Connection, [string]$Text, [hashtable]$Parameters = @{}) {
    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $Text
        $cmd.CommandTimeout = 30
        foreach ($kv in $Parameters.GetEnumerator()) {
            [void]$cmd.Parameters.AddWithValue("@$($kv.Key)", $kv.Value)
        }
        $reader = $cmd.ExecuteReader()
        try {
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = $reader.GetValue($i)
                }
                [pscustomobject]$row
            }
        } finally { $reader.Dispose() }
    } finally { $cmd.Dispose() }
}

$source = [System.Data.SqlClient.SqlConnection]::new(
    'Server=localhost;Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=True')
$target = $null
try {
    if ($Initialize) {
        Set-Service SQLSERVERAGENT -StartupType Automatic
        Start-Service SQLSERVERAGENT
    }
    $source.Open()
    if ($Initialize) {
        $setup = Get-Content -Raw (Join-Path (Split-Path $PSScriptRoot) 'sql\setup.sql')
        foreach ($batch in ($setup -split '(?im)^\s*GO\s*$')) {
            if ($batch.Trim()) { Invoke-Query $source $batch }
        }
    }
    $source.ChangeDatabase('FabricMirrorLab')
    if ($RepairNetChanges) {
        if (!$Initialize) { throw 'RepairNetChanges requires Initialize.' }
        Invoke-Query $source @'
IF EXISTS (SELECT 1 FROM cdc.change_tables WHERE capture_instance = N'dbo_Orders' AND supports_net_changes = 0)
BEGIN
    EXEC sys.sp_cdc_disable_table @source_schema = N'dbo', @source_name = N'Orders', @capture_instance = N'dbo_Orders';
    EXEC sys.sp_cdc_enable_table @source_schema = N'dbo', @source_name = N'Orders',
        @role_name = N'OrdersCdcReaders', @supports_net_changes = 1, @allow_partition_switch = 0;
END;
'@
    }
    if ($CdcPollingSeconds) {
        Invoke-Query $source @'
DECLARE @JobId uniqueidentifier, @Interval bigint;
SELECT @JobId = job_id, @Interval = pollinginterval
FROM msdb.dbo.cdc_jobs
WHERE database_id = DB_ID() AND job_type = N'capture';
IF @JobId IS NULL THROW 51004, 'The SQL Server Agent CDC capture job is missing.', 1;
IF @Interval <> @Seconds
    EXEC sys.sp_cdc_change_job @job_type = N'capture', @pollinginterval = @Seconds;

DECLARE @AgentSession int = (SELECT MAX(session_id) FROM msdb.dbo.syssessions);
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity
           WHERE session_id = @AgentSession AND job_id = @JobId
             AND start_execution_date IS NOT NULL AND stop_execution_date IS NULL)
BEGIN
    EXEC sys.sp_cdc_stop_job @job_type = N'capture';
    DECLARE @Deadline datetime2 = DATEADD(second, 20, SYSUTCDATETIME());
    WHILE EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity
                  WHERE session_id = @AgentSession AND job_id = @JobId
                    AND start_execution_date IS NOT NULL AND stop_execution_date IS NULL)
    BEGIN
        IF SYSUTCDATETIME() >= @Deadline
            THROW 51005, 'The CDC capture job did not stop in time.', 1;
        WAITFOR DELAY '00:00:00.250';
    END;
END;
EXEC sys.sp_cdc_start_job @job_type = N'capture';
'@ @{ Seconds = $CdcPollingSeconds }
    }
    $job = Invoke-Query $source 'SELECT pollinginterval FROM msdb.dbo.cdc_jobs
        WHERE database_id = DB_ID() AND job_type = N''capture'''
    if ($null -eq $job -or ($CdcPollingSeconds -and $job.pollinginterval -ne $CdcPollingSeconds)) {
        throw 'The SQL Server Agent CDC capture job is missing or has an unexpected polling interval.'
    }
    if ($MirrorPassword) {
        if (!$Initialize) { throw 'MirrorPassword requires Initialize.' }
        Invoke-Query $source @'
DECLARE @Quoted nvarchar(258) = QUOTENAME(@Password, '''');
IF @Quoted IS NULL THROW 51003, 'Invalid mirror login password.', 1;
IF SUSER_ID(N'fabric_lab_reader') IS NULL
    EXEC (N'CREATE LOGIN fabric_lab_reader WITH PASSWORD = ' + @Quoted + N', CHECK_POLICY = ON');
IF USER_ID(N'fabric_lab_reader') IS NULL
    CREATE USER fabric_lab_reader FOR LOGIN fabric_lab_reader;
GRANT CONNECT, SELECT TO fabric_lab_reader;
IF IS_ROLEMEMBER(N'OrdersCdcReaders', N'fabric_lab_reader') <> 1
    ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_lab_reader;
'@ @{ Password = [pscredential]::new('sql', $MirrorPassword).GetNetworkCredential().Password }
        $login = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
            'Server=tcp:127.0.0.1,1433;Database=FabricMirrorLab;Encrypt=True;TrustServerCertificate=True')
        $login['User ID'] = 'fabric_lab_reader'
        $login['Password'] = [pscredential]::new('sql', $MirrorPassword).GetNetworkCredential().Password
        $reader = [System.Data.SqlClient.SqlConnection]::new($login.ConnectionString)
        try {
            $reader.Open()
            Invoke-Query $reader 'SELECT TOP (0) OrderId FROM dbo.Orders'
            $minLsn = Invoke-Query $reader "SELECT sys.fn_cdc_get_min_lsn('dbo_Orders') AS MinLsn"
            if ($minLsn.MinLsn -is [DBNull] -or -not ($minLsn.MinLsn | Where-Object { $_ -ne 0 })) {
                throw 'The mirror login cannot access the Orders CDC capture instance.'
            }
        } finally { $reader.Dispose() }
    }
    if ($FabricEndpoint -or $MirrorName -or $FabricToken) {
        if (-not ($FabricEndpoint -and $MirrorName -and $FabricToken)) {
            throw 'FabricEndpoint, MirrorName and FabricToken must be provided together.'
        }
        $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
        $builder['Data Source'] = "tcp:${FabricEndpoint},1433"
        $builder['Initial Catalog'] = $MirrorName
        $builder['Encrypt'] = $true
        $target = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
        $target.AccessToken = [pscredential]::new('token', $FabricToken).GetNetworkCredential().Password
        $target.Open()
        $deadline = [DateTime]::UtcNow.AddMinutes(5)
        do {
            try {
                Invoke-Query $target 'SELECT TOP (0) OrderId FROM dbo.Orders'
                break
            } catch {
                $cause = $_.Exception.GetBaseException()
                if ($cause -isnot [System.Data.SqlClient.SqlException] -or $cause.Number -ne 208 -or
                    [DateTime]::UtcNow -ge $deadline) { throw }
                Start-Sleep -Seconds 5
            }
        } while ($true)
    }

    $run = [guid]::NewGuid().ToString()
    $results = foreach ($cycle in 1..$Cycles) {
        $order = $null
        foreach ($operation in 'INSERT', 'UPDATE', 'DELETE', 'INSERT') {
            $written = Invoke-Query $source 'EXEC dbo.WriteOrder @RunId, @Operation, @OrderId' @{
                RunId = $run; Operation = $operation
                OrderId = if ($null -eq $order) { [DBNull]::Value } else { $order }
            }
            $order = $written.OrderId
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $seen = $false
            do {
                if ($null -eq $target) {
                    $opCode = @{INSERT = 2; UPDATE = 4; DELETE = 1}[$operation]
                    $hit = Invoke-Query $source 'SELECT TOP (1) 1 AS Seen FROM cdc.dbo_Orders_CT
                        WHERE OrderId = @OrderId AND RunId = @RunId AND __$operation = @OpCode' @{
                        OrderId = $order; RunId = $run; OpCode = $opCode
                    }
                    $seen = $null -ne $hit
                } else {
                    $row = Invoke-Query $target 'SELECT Status FROM dbo.Orders WHERE OrderId = @OrderId AND RunId = @RunId' @{
                        OrderId = $order; RunId = $run
                    }
                    $seen = switch ($operation) {
                        'INSERT' { $row.Status -eq 'New' }
                        'UPDATE' { $row.Status -eq 'Paid' }
                        'DELETE' { $null -eq $row }
                    }
                }
                if (-not $seen) { Start-Sleep -Milliseconds $PollMilliseconds }
            } until ($seen -or $timer.Elapsed.TotalSeconds -ge $TimeoutSeconds)
            if (-not $seen) { throw "$operation for order $order timed out in cycle $cycle." }
            [pscustomobject]@{
                operation = $operation
                visibilityMs = $timer.ElapsedMilliseconds
            }
        }
    }
    $aggregate = 'SELECT COUNT_BIG(*) AS N, SUM(Amount) AS Total FROM dbo.Orders WHERE RunId = @RunId'
    $retained = Invoke-Query $source $aggregate @{RunId = $run}
    if ($retained.N -ne $Cycles) { throw "Expected $Cycles retained orders; found $($retained.N)." }
    if ($null -ne $target) {
        $replicated = Invoke-Query $target $aggregate @{RunId = $run}
        if ($replicated.N -ne $retained.N -or $replicated.Total -ne $retained.Total) {
            throw 'Final source and Fabric order counts or amounts differ.'
        }
    }
    [pscustomobject]@{
        measurement = if ($null -eq $target) { 'Source CDC' } else { 'Fabric SQL analytics endpoint' }
        runId = $run
        retainedOrders = $retained.N
        retainedTotal = $retained.Total
        pollMilliseconds = $PollMilliseconds
        cdcPollingSeconds = $job.pollinginterval
        operations = @($results | Group-Object operation | ForEach-Object {
            $times = @($_.Group.visibilityMs | Sort-Object)
            [pscustomobject]@{
                operation = $_.Name; samples = $times.Count
                p50Ms = $times[[int][Math]::Ceiling($times.Count * 0.50) - 1]
                p95Ms = $times[[int][Math]::Ceiling($times.Count * 0.95) - 1]
                maxMs = $times[-1]
            }
        })
    } | ConvertTo-Json -Depth 4 -Compress
} finally {
    if ($null -ne $target) { $target.Dispose() }
    $source.Dispose()
}
