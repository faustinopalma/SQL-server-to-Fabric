[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][ValidateSet('ag','fci')][string]$Lab,
    [Parameter(Mandatory)][string]$Label,
    [ValidateSet('Sustained','Planned','Repeated','Loss','Large')][string]$Scenario = 'Sustained',
    [ValidateRange(60,1500)][int]$Seconds = 900,
    [ValidateRange(0,10000)][int]$TransactionsPerSecond = 250,
    [ValidateRange(1,64)][int]$Streams = 4,
    [ValidateRange(1,5000)][int]$RowsPerTransaction = 20,
    # Offset of the first fault from the start of the load.
    [int]$FaultAtSeconds = 300,
    # Repeated: number of planned failovers and the delay between their start times.
    [int]$FaultCount = 3,
    [int]$FaultIntervalSeconds = 180,
    # Loss: VM stopped without shutdown, and how long it stays down.
    [string]$PrimaryVm,
    [int]$DownSeconds = 300,
    # Large: OrderId range touched by one UPDATE; the fault (planned failover) hits while it runs.
    [long]$LargeFrom = 0,
    [long]$LargeTo = 0,
    # Extra watcher time after the load so Fabric can drain the backlog.
    [ValidateRange(60,2400)][int]$CatchUpSeconds = 600,
    [ValidateRange(1,30)][int]$PollSeconds = 3,
    # Mirror item to observe: native-mirror.json (Fabric mirroring) or publisher-mirror.json (CDC publisher, FCI lab).
    [string]$MirrorFile = 'native-mirror.json'
)

# Runs on the workstation. Captures the Fabric baseline, starts the Fabric watcher, drives the load on the DC
# through Run Command, injects the scenario's faults from a background job, and measures landing afterwards.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\$Lab-$Prefix"
$results = Join-Path $private 'results'
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$mirror = Get-Content -Raw (Join-Path $private $MirrorFile) | ConvertFrom-Json
$invoke = if ($Lab -eq 'ag') { Join-Path $root 'labs\ag\Invoke-AgGuest.ps1' } else { Join-Path $root 'labs\fci\Invoke-FciGuest.ps1' }
$watch = Join-Path $root 'labs\fci\Watch-FciNativeMirror.ps1'
$measure = Join-Path $root 'labs\fci\Measure-FciLanding.ps1'
if ($Scenario -eq 'Loss' -and !$PrimaryVm) { throw 'Loss needs -PrimaryVm (the VM that currently owns the database).' }
if ($Scenario -eq 'Large' -and $LargeTo -le $LargeFrom) { throw 'Large needs -LargeFrom and -LargeTo.' }

function Get-Token([string]$Resource) {
    $t = az account get-access-token --subscription $config.subscription --resource $Resource --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$t) { throw "Could not obtain a token for $Resource." }
    $t
}
function Get-FabricBaseline {
    $headers = @{ Authorization = "Bearer $(Get-Token 'https://api.fabric.microsoft.com')" }
    $item = "https://api.fabric.microsoft.com/v1/workspaces/$($mirror.workspaceId)/mirroredDatabases/$($mirror.id)"
    $tables = Invoke-RestMethod "$item/getTablesMirroringStatus" -Method Post -Headers $headers
    $endpoint = (Invoke-RestMethod $item -Headers $headers).properties.sqlEndpointProperties.connectionString
    $c = [System.Data.SqlClient.SqlConnection]::new("Data Source=tcp:$endpoint,1433;Initial Catalog=$($mirror.displayName);Encrypt=True;Connect Timeout=15")
    $c.AccessToken = Get-Token 'https://database.windows.net/'
    $c.Open()
    try {
        $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 60
        $cmd.CommandText = 'SELECT MAX(EventId) FROM dbo.LoadEvents'
        $maxEvent = [long]$cmd.ExecuteScalar()
    } finally { $c.Dispose() }
    [pscustomobject]@{
        baseRows = [long](@($tables.data | Where-Object sourceTableName -eq 'LoadEvents')[0].metrics.processedRows)
        maxEventId = $maxEvent
    }
}

# Fabric must have drained earlier runs, otherwise BaseRows would not match the first new event.
$capacityConfig = Get-Content -Raw (Join-Path $root 'private\capacity.json') | ConvertFrom-Json
$capacity = az resource show -g $capacityConfig.resourceGroup -n $capacityConfig.name --resource-type Microsoft.Fabric/capacities --query properties.state -o tsv 2>$null
if ($capacity -and $capacity -ne 'Active') {
    # Tenant cost governance can suspend the capacity; resuming it lets mirroring continue from where it stopped.
    & (Join-Path $root 'labs\fci\Set-FciPower.ps1') -Prefix $Prefix -Lab $Lab -Action Start -CapacityOnly | Out-Null
    Start-Sleep -Seconds 60
}
# Cost governance can also convert disks of deallocated VMs to Standard HDD, which would invalidate the comparison.
$databaseDisks = az disk list -g $config.resourceGroup --query '[].{name:name, sku:sku.name, tier:tier}' -o json | ConvertFrom-Json |
    Where-Object { if ($Lab -eq 'ag') { $_.name -like "$Prefix-ag*" } else { $_.name -eq "$Prefix-sql-shared" } }
$wrongDisks = @($databaseDisks | Where-Object { $_.sku -ne 'Premium_LRS' -or $_.tier -ne 'P15' })
if (!$databaseDisks -or $wrongDisks) { throw "Database disks are not Premium SSD P15: $(($wrongDisks | ForEach-Object { "$($_.name)=$($_.sku)/$($_.tier)" }) -join ', ')" }
$fabricHeaders = @{ Authorization = "Bearer $(Get-Token 'https://api.fabric.microsoft.com')" }
$state = (Invoke-RestMethod "https://api.fabric.microsoft.com/v1/workspaces/$($mirror.workspaceId)/mirroredDatabases/$($mirror.id)/getMirroringStatus" -Method Post -Headers $fabricHeaders).status
if ($state -ne 'Running') { throw "Mirror $($mirror.displayName) is $state; start it before the test." }
$baseline = Get-FabricBaseline
# Fabric lands in batches minutes apart, so a stable value alone does not prove that earlier runs have landed.
$statusText = & $invoke -Prefix $Prefix -Phase Status -HostRole Node1 -DomainUser 2>&1 | Out-String
if ($statusText -notmatch '(?m)^MaxEventId\s*:\s*(\d+)') { throw 'Could not read MaxEventId from the source Status phase.' }
$sourceMaxEvent = [long]$Matches[1]
$drainDeadline = [DateTime]::UtcNow.AddMinutes(60)
while ($baseline.maxEventId -lt $sourceMaxEvent) {
    if ([DateTime]::UtcNow -gt $drainDeadline) { throw "Fabric MaxEventId $($baseline.maxEventId) did not reach the source $sourceMaxEvent within 60 minutes." }
    Start-Sleep -Seconds 60
    $baseline = Get-FabricBaseline
}
do {
    Start-Sleep -Seconds 45
    $previous = $baseline
    $baseline = Get-FabricBaseline
} while ($baseline.baseRows -ne $previous.baseRows -or $baseline.maxEventId -ne $previous.maxEventId)
"Baseline: LoadEvents processedRows=$($baseline.baseRows), MaxEventId=$($baseline.maxEventId) (source $sourceMaxEvent)"

$watchSeconds = [math]::Min(3600, $Seconds + 120 + $CatchUpSeconds)
$watcher = Start-Job -ArgumentList $watch, $Prefix, $Label, $Lab, $watchSeconds, $PollSeconds, $baseline.maxEventId, $MirrorFile -ScriptBlock {
    param($Script, $Prefix, $Label, $Lab, $Duration, $Poll, $After, $MirrorFile)
    & $Script -Prefix $Prefix -Label $Label -Lab $Lab -MirrorFile $MirrorFile -DurationSeconds $Duration -PollSeconds $Poll -AfterEventId $After -OrdersProbeEvery 100 | ConvertTo-Json -Compress
}

# Run Command needs about 40 s before the load actually starts on the DC; the report's startUtc gives the true offset.
$launchUtc = [DateTime]::UtcNow
$leadSeconds = 45
$faults = $null
if ($Scenario -ne 'Sustained') {
    $faults = Start-Job -ArgumentList $Scenario, $Lab, $invoke, $Prefix, $config.resourceGroup, $launchUtc, $leadSeconds,
        $FaultAtSeconds, $FaultCount, $FaultIntervalSeconds, $PrimaryVm, $DownSeconds -ScriptBlock {
        param($Scenario, $Lab, $Invoke, $Prefix, $Rg, $Launch, $Lead, $At, $Count, $Interval, $Vm, $Down)
        $ErrorActionPreference = 'Stop'
        function Wait-Until([double]$Offset) {
            $due = $Launch.AddSeconds($Lead + $Offset)
            $wait = ($due - [DateTime]::UtcNow).TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Seconds $wait }
        }
        function Invoke-Planned {
            $start = [DateTime]::UtcNow
            $phase = if ($Lab -eq 'ag') { 'Failover' } else { 'Move' }
            $out = & $Invoke -Prefix $Prefix -Phase $phase -HostRole Node1 -DomainUser 2>&1 | Out-String
            "FAULT $phase requested $($start.ToString('o')) returned $([DateTime]::UtcNow.ToString('o')): $($out.Trim() -replace '\s+', ' ')"
        }
        switch ($Scenario) {
            { $_ -in 'Planned', 'Large' } { Wait-Until $At; Invoke-Planned }
            'Repeated' { for ($i = 0; $i -lt $Count; $i++) { Wait-Until ($At + $i * $Interval); Invoke-Planned } }
            'Loss' {
                Wait-Until $At
                $start = [DateTime]::UtcNow
                $null = az vm stop -g $Rg -n $Vm --skip-shutdown --no-wait --only-show-errors
                "FAULT stop $Vm requested $($start.ToString('o'))"
                Start-Sleep -Seconds $Down
                $start = [DateTime]::UtcNow
                $null = az vm start -g $Rg -n $Vm --only-show-errors
                "FAULT start $Vm requested $($start.ToString('o')) running $([DateTime]::UtcNow.ToString('o'))"
            }
        }
    }
}

$stressArgs = @{
    Prefix = $Prefix; Phase = 'Stress'; HostRole = 'DC'; DomainUser = $true; Steps = "$Streams"
    RowsPerTransaction = $RowsPerTransaction; TransactionsPerSecond = $TransactionsPerSecond
    WorkloadSeconds = $Seconds; Label = $Label
}
if ($Scenario -eq 'Large') {
    $stressArgs.LargeAtSeconds = $FaultAtSeconds - 20
    $stressArgs.LargeFrom = $LargeFrom
    $stressArgs.LargeTo = $LargeTo
}
$stressOutput = & $invoke @stressArgs 2>&1 | Out-String
$stressOutput.Trim()

# A fault-job error must not abort the run: the watcher job would die with this process.
$faultOutput = if ($faults) {
    $faults | Wait-Job | Receive-Job -ErrorAction SilentlyContinue -ErrorVariable faultErrors | Out-String
    if ($faultErrors) { "FAULT errors: $($faultErrors -join ' | ')" }
} else { '' }
$faultOutput = ($faultOutput | Out-String)
if ($faultOutput) { $faultOutput.Trim() }
"Waiting for the Fabric watcher (up to $watchSeconds s from launch)..."
$watchResult = @($watcher | Wait-Job | Receive-Job)[-1] | ConvertFrom-Json
$landing = & $measure -Prefix $Prefix -Label $Label -Lab $Lab -BaseRows $baseline.baseRows

$summary = [ordered]@{
    label = $Label; lab = $Lab; scenario = $Scenario; mirrorFile = $MirrorFile; launchUtc = $launchUtc.ToString('o')
    offeredTps = $TransactionsPerSecond; streams = $Streams; rowsPerTransaction = $RowsPerTransaction; seconds = $Seconds
    baseline = $baseline; faults = $faultOutput.Trim(); stress = $stressOutput.Trim(); watcher = $watchResult; landing = $landing
}
$summary | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $results "$Label-summary.json")
$watchResult | Format-List | Out-String
$landing | Format-List | Out-String
