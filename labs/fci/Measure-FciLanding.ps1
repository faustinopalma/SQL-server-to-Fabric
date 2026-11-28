[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][string]$Label,
    [ValidateSet('fci','ag')][string]$Lab = 'fci',
    # dbo.LoadEvents rows already mirrored before this run (processedRows is cumulative since the mirror started).
    [Parameter(Mandatory)][long]$BaseRows
)

# Splits the watcher's end-to-end latency into OneLake landing time and SQL analytics endpoint visibility.
# LoadEvents is append-only, so the n-th event of a run lands in the first batch whose cumulative
# processedRows reaches BaseRows + n; that batch's lastSyncDateTime is the event's landing time.
$ErrorActionPreference = 'Stop'
$results = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\$Lab-$Prefix\results"
$events = @(Import-Csv (Join-Path $results "$Label-events.csv"))
$culture = [Globalization.CultureInfo]::InvariantCulture
$utc = [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal'
function ConvertTo-Utc([string]$Value) {
    # Older status files hold UTC values serialized without a zone.
    $formats = @('o', 'MM/dd/yyyy HH:mm:ss', 'M/d/yyyy h:mm:ss tt', 'M/d/yyyy H:mm:ss')
    foreach ($format in $formats) {
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($Value, $format, $culture, $utc, [ref]$parsed)) { return $parsed }
    }
    [DateTime]::Parse($Value, $culture, $utc)
}
$batches = @(Import-Csv (Join-Path $results "$Label-status.csv") |
    Where-Object { $_.table -eq 'dbo.LoadEvents' -and $_.lastSyncUtc } |
    ForEach-Object { [pscustomobject]@{ rows = [long]$_.processedRows; landedUtc = ConvertTo-Utc $_.lastSyncUtc } } |
    Sort-Object rows -Unique)

$landing = [Collections.Generic.List[double]]::new()
$visibility = [Collections.Generic.List[double]]::new()
# Batches are sorted by cumulative rows and events by arrival, so one forward pass pairs them.
$b = 0
for ($i = 0; $i -lt $events.Count; $i++) {
    while ($b -lt $batches.Count -and $batches[$b].rows -lt $BaseRows + $i + 1) { $b++ }
    if ($b -ge $batches.Count) { break }
    $batch = $batches[$b]
    $committed = ConvertTo-Utc $events[$i].committedUtc
    $seen = ConvertTo-Utc $events[$i].seenUtc
    $landing.Add(($batch.landedUtc - $committed).TotalSeconds)
    $visibility.Add(($seen - $batch.landedUtc).TotalSeconds)
}
function Get-Percentile($values, [double]$p) {
    if (!$values.Count) { return $null }
    $sorted = $values.ToArray(); [Array]::Sort($sorted)
    [math]::Round($sorted[[math]::Min($sorted.Count - 1, [math]::Ceiling($p * $sorted.Count) - 1)], 1)
}
$runBatches = @($batches | Where-Object rows -gt $BaseRows)
$intervals = for ($i = 1; $i -lt $runBatches.Count; $i++) { ($runBatches[$i].landedUtc - $runBatches[$i - 1].landedUtc).TotalSeconds }
# Orders carries the volume: rows applied per landed batch show whether Fabric keeps pace with the source.
$orders = @(Import-Csv (Join-Path $results "$Label-status.csv") |
    Where-Object { $_.table -eq 'dbo.Orders' -and $_.lastSyncUtc } |
    ForEach-Object { [pscustomobject]@{ rows = [long]$_.processedRows; landedUtc = ConvertTo-Utc $_.lastSyncUtc } } |
    Sort-Object rows -Unique)
$ordersApplied = if ($orders.Count -gt 1) { $orders[-1].rows - $orders[0].rows } else { 0 }
$ordersSpan = if ($orders.Count -gt 1) { ($orders[-1].landedUtc - $orders[0].landedUtc).TotalSeconds } else { 0 }
[pscustomobject]@{
    label = $Label
    eventsMatched = $landing.Count
    landingP50 = Get-Percentile $landing 0.50
    landingP95 = Get-Percentile $landing 0.95
    landingMax = Get-Percentile $landing 1.0
    endpointLagP50 = Get-Percentile $visibility 0.50
    endpointLagMax = Get-Percentile $visibility 1.0
    batches = $runBatches.Count
    maxBatchIntervalSeconds = if ($intervals) { [math]::Round(($intervals | Measure-Object -Maximum).Maximum, 0) }
    ordersRowsApplied = $ordersApplied
    ordersRowsPerSecond = if ($ordersSpan -gt 0) { [math]::Round($ordersApplied / $ordersSpan) }
    ordersMaxBatchRows = if ($orders.Count -gt 1) { (@(for ($i = 1; $i -lt $orders.Count; $i++) { $orders[$i].rows - $orders[$i - 1].rows }) | Measure-Object -Maximum).Maximum }
}
