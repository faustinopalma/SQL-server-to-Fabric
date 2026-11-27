[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][string]$Label,
    [ValidateSet('fci','ag')][string]$Lab = 'fci',
    [ValidateRange(30,3600)][int]$DurationSeconds = 600,
    [ValidateRange(1,30)][int]$PollSeconds = 2,
    [ValidateRange(5,120)][int]$StatusSeconds = 10,
    # Stop early once Fabric has caught up with this many events after the workload ended.
    [long]$ExpectedMaxEventId = 0,
    # Ignore events from earlier runs.
    [long]$AfterEventId = 0
)

# Runs on the workstation: the FCI VNet has no internet egress, so Fabric is observed from outside.
# Latency = first time an event row is visible through the SQL analytics endpoint minus its source commit time.
$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\$Lab-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$mirror = Get-Content -Raw (Join-Path $private 'native-mirror.json') | ConvertFrom-Json
$results = Join-Path $private 'results'
[void](New-Item $results -ItemType Directory -Force)

function Get-Token([string]$Resource) {
    $t = az account get-access-token --subscription $config.subscription --resource $Resource --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$t) { throw "Could not obtain a token for $Resource." }
    $t
}
$fabricHeaders = @{ Authorization = "Bearer $(Get-Token 'https://api.fabric.microsoft.com')" }
$item = "https://api.fabric.microsoft.com/v1/workspaces/$($mirror.workspaceId)/mirroredDatabases/$($mirror.id)"
$endpoint = (Invoke-RestMethod $item -Headers $fabricHeaders).properties.sqlEndpointProperties.connectionString
if (!$endpoint) { throw 'The SQL analytics endpoint is not provisioned.' }
$sqlToken = Get-Token 'https://database.windows.net/'
$builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new('Encrypt=True;Connect Timeout=15')
$builder['Data Source'] = "tcp:$endpoint,1433"
$builder['Initial Catalog'] = $mirror.displayName

function Open-Target {
    $c = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
    $c.AccessToken = $sqlToken
    $c.Open()
    $c
}

$events = [Collections.Generic.List[object]]::new()
$statusLog = [Collections.Generic.List[object]]::new()
$queryErrors = 0
$last = $AfterEventId
$target = $null
$clock = [Diagnostics.Stopwatch]::StartNew()
$nextStatus = 0
$nextToken = 300
while ($clock.Elapsed.TotalSeconds -lt $DurationSeconds) {
    if ($clock.Elapsed.TotalSeconds -ge $nextToken) {
        # The CLI hands out cached tokens that can expire mid-run; refresh both well before that.
        $nextToken = $clock.Elapsed.TotalSeconds + 300
        $fabricHeaders = @{ Authorization = "Bearer $(Get-Token 'https://api.fabric.microsoft.com')" }
        $sqlToken = Get-Token 'https://database.windows.net/'
        if ($target) { $target.Dispose(); $target = $null }
    }
    if ($clock.Elapsed.TotalSeconds -ge $nextStatus) {
        $nextStatus = $clock.Elapsed.TotalSeconds + $StatusSeconds
        try {
            $s = Invoke-RestMethod "$item/getMirroringStatus" -Method Post -Headers $fabricHeaders
            $t = Invoke-RestMethod "$item/getTablesMirroringStatus" -Method Post -Headers $fabricHeaders
            foreach ($row in $t.data) {
                $statusLog.Add([pscustomobject]@{
                    utc = [DateTime]::UtcNow.ToString('o'); mirror = $s.status; table = "$($row.sourceSchemaName).$($row.sourceTableName)"
                    tableStatus = $row.status; processedRows = $row.metrics.processedRows
                    lastSyncUtc = if ($row.metrics.lastSyncDateTime) { ([DateTime]$row.metrics.lastSyncDateTime).ToUniversalTime().ToString('o') }
                    error = $row.errorMessage
                })
            }
            if (!$t.data) { $statusLog.Add([pscustomobject]@{ utc = [DateTime]::UtcNow.ToString('o'); mirror = $s.status }) }
        } catch {
            $statusLog.Add([pscustomobject]@{ utc = [DateTime]::UtcNow.ToString('o'); mirror = "API error: $($_.Exception.Message)" })
        }
    }
    try {
        if (!$target -or $target.State -ne 'Open') { $target = Open-Target }
        $cmd = $target.CreateCommand()
        $cmd.CommandTimeout = 20
        $cmd.CommandText = 'SELECT EventId, OrderId, Operation, PhysicalNode, CommittedAtUtc FROM dbo.LoadEvents WHERE EventId > @Last ORDER BY EventId'
        [void]$cmd.Parameters.AddWithValue('@Last', $last)
        $reader = $cmd.ExecuteReader()
        $seen = [DateTime]::UtcNow
        try {
            while ($reader.Read()) {
                $committed = [DateTime]::SpecifyKind($reader.GetDateTime(4), 'Utc')
                $events.Add([pscustomobject]@{
                    eventId = $reader.GetInt64(0); orderId = $reader.GetInt32(1); operation = $reader.GetString(2)
                    node = $reader.GetString(3); committedUtc = $committed.ToString('o'); seenUtc = $seen.ToString('o')
                    latencySeconds = [math]::Round(($seen - $committed).TotalSeconds, 2)
                })
                $last = $reader.GetInt64(0)
            }
        } finally { $reader.Dispose(); $cmd.Dispose() }
    } catch {
        $queryErrors++
        if ($target) { $target.Dispose(); $target = $null }
        if ($_.Exception.Message -match 'Invalid object name') { Start-Sleep -Seconds 5 }
    }
    if ($ExpectedMaxEventId -gt 0 -and $last -ge $ExpectedMaxEventId) { break }
    Start-Sleep -Seconds $PollSeconds
}
if ($target) { $target.Dispose() }

# Final Fabric aggregates, comparable with the source-side Status phase.
$parity = $null
try {
    $target = Open-Target
    $cmd = $target.CreateCommand()
    $cmd.CommandTimeout = 60
    $cmd.CommandText = @'
SELECT (SELECT COUNT(*) FROM dbo.Orders) AS Orders,
       (SELECT SUM(CONVERT(bigint, OrderId)) FROM dbo.Orders) AS OrderIdSum,
       (SELECT SUM(Amount) FROM dbo.Orders) AS AmountSum,
       (SELECT COUNT(*) FROM dbo.LoadEvents) AS LoadEvents,
       (SELECT MAX(EventId) FROM dbo.LoadEvents) AS MaxEventId
'@
    $reader = $cmd.ExecuteReader()
    if ($reader.Read()) {
        $parity = "Orders=$($reader[0]);OrderIdSum=$($reader[1]);AmountSum=$($reader[2]);LoadEvents=$($reader[3]);MaxEventId=$($reader[4])"
    }
    $reader.Dispose(); $target.Dispose()
} catch { $parity = "error: $($_.Exception.Message)" }

$events | Export-Csv (Join-Path $results "$Label-events.csv")
$statusLog | Export-Csv (Join-Path $results "$Label-status.csv")
function Get-Percentile($values, [double]$p) {
    if (!$values) { return $null }
    $sorted = @($values | Sort-Object)
    $sorted[[math]::Min($sorted.Count - 1, [math]::Ceiling($p * $sorted.Count) - 1)]
}
$latency = @($events.latencySeconds)
$arrivalGap = 0
for ($i = 1; $i -lt $events.Count; $i++) {
    $gap = ([DateTime]$events[$i].committedUtc - [DateTime]$events[$i - 1].committedUtc).TotalSeconds
    if ($gap -gt $arrivalGap) { $arrivalGap = [math]::Round($gap, 1) }
}
[pscustomobject]@{
    label = $Label
    events = $events.Count
    maxEventId = $last
    latencyP50 = Get-Percentile $latency 0.50
    latencyP95 = Get-Percentile $latency 0.95
    latencyMax = Get-Percentile $latency 1.0
    nodes = ($events | Group-Object node | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ','
    maxCommitGapSeconds = $arrivalGap
    mirrorStatuses = ($statusLog.mirror | Select-Object -Unique) -join ','
    tableStatuses = ($statusLog | Where-Object table | ForEach-Object { "$($_.table)=$($_.tableStatus)" } | Select-Object -Unique) -join ','
    tableErrors = ($statusLog.error | Where-Object { $_ } | Select-Object -Unique) -join ' | '
    queryErrors = $queryErrors
    fabricParity = $parity
    seconds = [math]::Round($clock.Elapsed.TotalSeconds)
}
