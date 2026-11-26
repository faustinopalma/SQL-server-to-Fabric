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
    if ($CdcPollingSeconds) {
        Invoke-Query $source @'
IF EXISTS (SELECT 1 FROM msdb.dbo.cdc_jobs
           WHERE database_id = DB_ID() AND job_type = N'capture' AND pollinginterval <> @Seconds)
BEGIN
    EXEC sys.sp_cdc_change_job @job_type = N'capture', @pollinginterval = @Seconds;
    EXEC sys.sp_cdc_stop_job @job_type = N'capture';
    EXEC sys.sp_cdc_start_job @job_type = N'capture';
END;
'@ @{ Seconds = $CdcPollingSeconds }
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
        cdcPollingSeconds = (Invoke-Query $source 'SELECT pollinginterval FROM msdb.dbo.cdc_jobs
            WHERE database_id = DB_ID() AND job_type = N''capture''').pollinginterval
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
