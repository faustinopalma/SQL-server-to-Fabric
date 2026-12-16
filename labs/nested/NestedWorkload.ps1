param($Data)

# Paced synthetic I/U/D cycles against each FCI network name, one background job per instance. Runs on DC01
# as a domain administrator (Windows authentication). Each operation keeps its GUID across retries, so
# dbo.ApplyOrderChange stays idempotent when a commit is acknowledged during a failover.
$loop = {
    param([string]$Server, [int]$Seconds, [double]$Rate, [string]$Database)
    $ErrorActionPreference = 'Stop'
    $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
        'Integrated Security=True;Encrypt=True;Connect Timeout=4;Pooling=False')
    $b['Initial Catalog'] = $Database
    $b['Data Source'] = "tcp:$Server"
    $transient = -2, 0, 20, 53, 64, 121, 233, 258, 596, 823, 824, 922, 926, 942, 945, 976, 978, 983, 1205, 3313, 3314, 3414, 3906, 4060, 9001, 10053, 10054, 10060, 11001, 40613
    $connection = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
    $connection.Open()
    $cmd = $connection.CreateCommand()
    $cmd.CommandText = 'SELECT ISNULL(MAX(OrderId), 0) FROM dbo.LoadEvents'
    $first = [int]$cmd.ExecuteScalar() + 2
    $first += $first % 2
    $cmd.Dispose()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $interval = 1000.0 / $Rate
    $ops = 0; $retries = 0; $maxOutageMs = 0; $outageStartUtc = $null; $nodes = @{}; $transitions = @(); $lastNode = $null; $cycle = 0
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        $a = $first + 2 * $cycle; $c = $a + 1; $cycle++
        foreach ($step in @(@('I', $a, 10), @('U', $a, 11.25), @('I', $c, 12), @('D', $a, 0))) {
            $operationId = [guid]::NewGuid()
            $outage = $null
            while ($true) {
                try {
                    if (!$connection -or $connection.State -ne 'Open') {
                        if ($connection) { $connection.Dispose() }
                        $connection = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
                        $connection.Open()
                    }
                    $cmd = $connection.CreateCommand()
                    $cmd.CommandText = 'EXEC dbo.ApplyOrderChange @OperationId,@OrderId,@Operation,@Amount'
                    $cmd.CommandTimeout = 10
                    [void]$cmd.Parameters.AddWithValue('@OperationId', $operationId)
                    [void]$cmd.Parameters.AddWithValue('@OrderId', [int]$step[1])
                    [void]$cmd.Parameters.AddWithValue('@Operation', [string]$step[0])
                    [void]$cmd.Parameters.AddWithValue('@Amount', [decimal]$step[2])
                    $node = [string]$cmd.ExecuteScalar()
                    $cmd.Dispose()
                    break
                } catch {
                    $cause = $_.Exception.GetBaseException()
                    if ($cause -isnot [System.Data.SqlClient.SqlException] -and $cause -isnot [ComponentModel.Win32Exception] -and
                        $cause -isnot [InvalidOperationException]) { throw }
                    if ($cause -is [System.Data.SqlClient.SqlException] -and $cause.Number -notin $transient -and $cause.Class -lt 20) { throw }
                    if (!$outage) { $outage = [Diagnostics.Stopwatch]::StartNew(); $outageStart = [DateTime]::UtcNow }
                    if ($outage.Elapsed.TotalSeconds -gt 900) { throw "Source unavailable for 900 s: $($cause.Message)" }
                    $retries++
                    if ($connection) { $connection.Dispose(); $connection = $null }
                    Start-Sleep -Milliseconds 500
                }
            }
            if ($outage -and $outage.ElapsedMilliseconds -gt $maxOutageMs) { $maxOutageMs = $outage.ElapsedMilliseconds; $outageStartUtc = $outageStart.ToString('o') }
            $ops++
            $nodes[$node] = 1 + [int]$nodes[$node]
            if ($node -ne $lastNode) { $transitions += "$([DateTime]::UtcNow.ToString('o')) $node"; $lastNode = $node }
            $sleep = [int]($ops * $interval - $clock.ElapsedMilliseconds)
            if ($sleep -gt 0) { Start-Sleep -Milliseconds $sleep }
        }
    }
    if ($connection) { $connection.Dispose() }
    [pscustomobject]@{
        server = $Server; operations = $ops; firstOrderId = $first; lastOrderId = $first + 2 * $cycle - 1
        seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1); retries = $retries
        maxClientOutageMs = $maxOutageMs; maxOutageStartUtc = $outageStartUtc
        nodes = ($nodes.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ','
        ownerChanges = $transitions -join ' | '
    } | ConvertTo-Json -Compress
}
$jobs = foreach ($s in @($Data.servers)) { Start-Job -ScriptBlock $loop -ArgumentList $s, ([int]$Data.seconds), ([double]$Data.rate), $(if ($Data.database) { [string]$Data.database } else { 'FciMirrorLab' }) }
$null = $jobs | Wait-Job
foreach ($j in $jobs) {
    $r = Receive-Job $j -ErrorVariable failed 2>$null
    if ($failed) { "WORKLOAD_ERROR $($j.Id): $($failed[0])" } else { $r }
    Remove-Job $j -Force
}
