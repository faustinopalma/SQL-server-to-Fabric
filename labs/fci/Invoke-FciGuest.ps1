[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][ValidateSet('Domain','Accounts','Join','Cluster','Witness','ShareMedia','CopyMedia','Install','AddNode','Endpoint','Initialize','Firewall','Status','Workload','Exercise','Move','Diagnose','StressSetup','Stress','CdcCleanup','PublisherGrant','PublisherInstall','PublisherChaos')][string]$Phase,
    [Parameter(Mandatory)][ValidateSet('DC','Node1','Node2','Media')][string]$HostRole,
    [switch]$DomainUser,
    [ValidateRange(100,2147483600)][int]$FirstOrderId = 100,
    [ValidateRange(10,1500)][int]$WorkloadSeconds = 300,
    [ValidateRange(1,200)][int]$WorkloadRate = 10,
    # Stress phase: comma-separated stream counts (several values run a calibration sweep), rows per
    # transaction, total offered transactions per second (0 = closed loop), and a label for the report files.
    [string]$Steps = '4',
    [ValidateRange(1,5000)][int]$RowsPerTransaction = 100,
    [ValidateRange(0,10000)][double]$TransactionsPerSecond = 0,
    [string]$Label = 'stress',
    [int]$LargeAtSeconds = 0,
    [int]$LargeFrom = 0,
    [int]$LargeTo = 0,
    # CdcCleanup phase: change rows newer than this many minutes are kept.
    [ValidateRange(5,4320)][int]$KeepMinutes = 60,
    # PublisherInstall phase: Windows build of labs/fci/publisher-rs published by the CI workflow.
    [string]$PublisherUrl = 'https://github.com/faustinopalma/SQL-server-to-Fabric/releases/download/publisher-latest/cdc-publisher.exe',
    # PublisherChaos phase: source-side change used by the publisher's adversarial tests.
    [ValidateSet('AddColumn','DropColumn','RetentionGap','StopCapture','StartCapture')][string]$ChaosAction = 'StopCapture'
)

$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\fci-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$credential = Import-Clixml (Join-Path $private 'admin.clixml')
$serviceFile = Join-Path $private 'service.clixml'
if (!(Test-Path $serviceFile)) {
    $pw = ConvertTo-SecureString ('Ab9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    [pscredential]::new('fcisqlsvc', $pw) | Export-Clixml $serviceFile
}
$service = Import-Clixml $serviceFile
$mediaFile = Join-Path $private 'media.json'
if (Test-Path $mediaFile) {
    $media = Get-Content -Raw $mediaFile | ConvertFrom-Json
    $config | Add-Member -NotePropertyName mediaHost -NotePropertyValue $media.name -Force
    $config | Add-Member -NotePropertyName mediaIp -NotePropertyValue $media.ip -Force
} elseif ($HostRole -eq 'Media' -or $Phase -eq 'CopyMedia') {
    throw 'Run New-FciSqlMedia.ps1 first.'
}
$vm = switch ($HostRole) { DC { $config.dc } Node1 { $config.nodes[0] } Node2 { $config.nodes[1] } Media { $config.mediaHost } }
$account = $credential.UserName
$netbios = $config.domain.Split('.')[0].ToUpperInvariant()
$protected = @(
    @{ name = 'AdminPassword'; value = $credential.GetNetworkCredential().Password }
    @{ name = 'ServicePassword'; value = $service.GetNetworkCredential().Password }
)
$guest = Get-Content -Raw (Join-Path $PSScriptRoot 'Configure-FciGuest.ps1')
if ($Phase -eq 'Initialize') {
    $scriptText = Get-Content -Raw (Join-Path $PSScriptRoot 'source.sql')
    $config | Add-Member -NotePropertyName sourceSql -NotePropertyValue $scriptText -Force
    $mirrorLoginFile = Join-Path $private 'mirror-login.clixml'
    if (!(Test-Path $mirrorLoginFile)) {
        $pw = ConvertTo-SecureString ('Cc9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
        [pscredential]::new('fabric_fci_reader', $pw) | Export-Clixml $mirrorLoginFile
    }
    $mirrorLogin = Import-Clixml $mirrorLoginFile
    $config | Add-Member -NotePropertyName mirrorLogin -NotePropertyValue $mirrorLogin.UserName -Force
    $protected += @{ name = 'PhaseSecret'; value = $mirrorLogin.GetNetworkCredential().Password }
}
if ($Phase -eq 'Workload') {
    $config | Add-Member -NotePropertyName firstOrderId -NotePropertyValue $FirstOrderId
    $config | Add-Member -NotePropertyName workloadSeconds -NotePropertyValue $WorkloadSeconds
    $config | Add-Member -NotePropertyName workloadRate -NotePropertyValue $WorkloadRate
}
if ($Phase -in 'StressSetup','Stress') {
    $stress = Join-Path (Split-Path $PSScriptRoot) 'stress'
    $config | Add-Member -NotePropertyName stressGuest -NotePropertyValue (Get-Content -Raw (Join-Path $stress 'StressGuest.ps1'))
    $config | Add-Member -NotePropertyName logBackupSql -NotePropertyValue (Get-Content -Raw (Join-Path $stress 'log-backup-job.sql'))
    $config | Add-Member -NotePropertyName stressSql -NotePropertyValue (Get-Content -Raw (Join-Path $stress 'stress.sql'))
    $config | Add-Member -NotePropertyName stressSource -NotePropertyValue (Get-Content -Raw (Join-Path $stress 'StressLoad.cs'))
    $config | Add-Member -NotePropertyName stressSteps -NotePropertyValue @($Steps -split ',' | ForEach-Object { [int]$_ })
    $config | Add-Member -NotePropertyName stressRows -NotePropertyValue $RowsPerTransaction
    $config | Add-Member -NotePropertyName stressTps -NotePropertyValue $TransactionsPerSecond
    $config | Add-Member -NotePropertyName stressSeconds -NotePropertyValue $WorkloadSeconds
    $config | Add-Member -NotePropertyName stressLabel -NotePropertyValue $Label
    $config | Add-Member -NotePropertyName largeAtSeconds -NotePropertyValue $LargeAtSeconds
    $config | Add-Member -NotePropertyName largeFrom -NotePropertyValue $LargeFrom
    $config | Add-Member -NotePropertyName largeTo -NotePropertyValue $LargeTo
}
if ($Phase -eq 'PublisherInstall') {
    $publisherMirror = Get-Content -Raw (Join-Path $private 'publisher-mirror.json') | ConvertFrom-Json
    $landing = "https://onelake.dfs.fabric.microsoft.com/$($publisherMirror.workspaceId)/$($publisherMirror.id)/Files/LandingZone"
    $toml = (Get-Content -Raw (Join-Path $PSScriptRoot 'publisher-rs\publisher.toml.example')) `
        -replace '(?m)^server = .*$', "server = `"$($config.sqlName).$($config.domain)`"" `
        -replace '(?m)^landing_zone = .*$', "landing_zone = `"$landing`""
    $config | Add-Member -NotePropertyName publisherToml -NotePropertyValue $toml
    $config | Add-Member -NotePropertyName publisherUrl -NotePropertyValue $PublisherUrl
    $config | Add-Member -NotePropertyName odbcUrl -NotePropertyValue 'https://go.microsoft.com/fwlink/?linkid=2378279'
}
if ($Phase -eq 'PublisherChaos') {
    $config | Add-Member -NotePropertyName chaosAction -NotePropertyValue $ChaosAction
}
if ($Phase -eq 'CdcCleanup') {
    $config | Add-Member -NotePropertyName cdcCleanupSql -NotePropertyValue (Get-Content -Raw (Join-Path (Split-Path $PSScriptRoot) 'stress\cdc-cleanup.sql'))
    $config | Add-Member -NotePropertyName keepMinutes -NotePropertyValue $KeepMinutes
}
if ($Phase -eq 'Exercise') {
    $mirror = Get-Content -Raw (Join-Path $private 'mirror.json') | ConvertFrom-Json
    $fabricToken = az account get-access-token --subscription $config.subscription --resource https://api.fabric.microsoft.com --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$fabricToken) { throw 'Could not obtain a Fabric API token.' }
    $item = Invoke-RestMethod "https://api.fabric.microsoft.com/v1/workspaces/$($mirror.workspaceId)/mirroredDatabases/$($mirror.id)" `
        -Headers @{ Authorization = "Bearer $fabricToken" }
    $endpoint = $item.properties.sqlEndpointProperties.connectionString
    if (!$endpoint) { throw 'Fabric SQL analytics endpoint is not provisioned.' }
    $config | Add-Member -NotePropertyName analyticsEndpoint -NotePropertyValue $endpoint
    $config | Add-Member -NotePropertyName mirrorName -NotePropertyValue $mirror.displayName
    $config | Add-Member -NotePropertyName firstOrderId -NotePropertyValue $FirstOrderId
    $config | Add-Member -NotePropertyName exercise -NotePropertyValue (Get-Content -Raw (Join-Path $PSScriptRoot 'Test-FciReplication.ps1'))
    $analyticsToken = az account get-access-token --subscription $config.subscription --resource https://database.windows.net/ --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$analyticsToken) { throw 'Could not obtain an analytics endpoint token.' }
    $protected += @{ name = 'PhaseSecret'; value = $analyticsToken }
}
$data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Compress)))
$code = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($guest))
if ($DomainUser) {
    # Run Command runAsUser gets a UAC-filtered token, which New-Cluster and SQL Setup reject.
    # The SYSTEM payload starts an elevated scheduled task under the domain account instead.
    $inner = @'
$ErrorActionPreference = 'Stop'
$d = { param($s) [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
$text = try {
    $cfg = (& $d '__CFG__') | ConvertFrom-Json
    $body = [scriptblock]::Create((& $d '__CODE__'))
    (& $body '__PHASE__' $cfg '__ACCOUNT__' (& $d '__AP__') '__SVC__' (& $d '__SP__') (& $d '__PS__') 2>&1 | Out-String) + 'FCI_PHASE_OK'
} catch {
    'FCI_PHASE_ERROR: ' + $_.Exception.GetBaseException().Message
}
Set-Content -Path '__OUT__' -Value $text -Encoding UTF8
'@
    $inner = $inner.Replace('__CFG__', $data).Replace('__CODE__', $code).Replace('__PHASE__', $Phase).
        Replace('__ACCOUNT__', $account).Replace('__SVC__', $service.UserName)
    $innerCode = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($inner))
    $payload = @"
param([string]`$AdminPassword,[string]`$ServicePassword,[string]`$PhaseSecret)
`$ErrorActionPreference = 'Stop'
`$dir = 'C:\FciLab\Run'
`$task = 'FciLabPhase$Phase'
`$file = Join-Path `$dir 'phase.ps1'
`$out = Join-Path `$dir 'phase.out'
try {
    [void](New-Item `$dir -ItemType Directory -Force)
    `$null = icacls `$dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F'
    Remove-Item `$out -ErrorAction SilentlyContinue
    `$e = { param(`$s) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]`$s)) }
    `$text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$innerCode'))
    `$text = `$text.Replace('__AP__', (& `$e `$AdminPassword)).Replace('__SP__', (& `$e `$ServicePassword)).
        Replace('__PS__', (& `$e `$PhaseSecret)).Replace('__OUT__', `$out)
    Set-Content -Path `$file -Value `$text -Encoding UTF8
    `$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File ```"`$file```""
    `$null = Register-ScheduledTask -TaskName `$task -Action `$action -User '$netbios\$account' -Password `$AdminPassword -RunLevel Highest -Force
    Start-ScheduledTask -TaskName `$task
    `$deadline = [DateTime]::UtcNow.AddMinutes(28)
    do { Start-Sleep -Seconds 3 } while (((Get-ScheduledTask -TaskName `$task).State -eq 'Running' -or !(Test-Path `$out)) -and [DateTime]::UtcNow -lt `$deadline)
    if (!(Test-Path `$out)) { throw "Scheduled task produced no output (last result `$((Get-ScheduledTaskInfo -TaskName `$task).LastTaskResult))." }
    `$result = Get-Content `$out -Raw
    `$result
    if (`$result -notmatch 'FCI_PHASE_OK') { exit 1 }
} catch {
    'FCI_PHASE_ERROR: ' + `$_.Exception.GetBaseException().Message
    exit 1
} finally {
    Unregister-ScheduledTask -TaskName `$task -Confirm:`$false -ErrorAction SilentlyContinue
    Remove-Item `$file, `$out -Force -ErrorAction SilentlyContinue
}
"@
} else {
$payload = @"
param([string]`$AdminPassword,[string]`$ServicePassword,[string]`$PhaseSecret)
`$ErrorActionPreference = 'Stop'
try {
    `$cfg = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$data')) | ConvertFrom-Json
    & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$code')))) '$Phase' `$cfg '$account' `$AdminPassword '$($service.UserName)' `$ServicePassword `$PhaseSecret
    'FCI_PHASE_OK'
} catch {
    'FCI_PHASE_ERROR: ' + `$_.Exception.GetBaseException().Message
    exit 1
}
"@
}
function Get-ArmHeaders {
    $token = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an Azure management token.' }
    @{ Authorization = "Bearer $token" }
}
# ARM occasionally answers 5xx or 429 for a minute; the guest job keeps running, so retry instead of failing the phase.
function Invoke-ArmRetry([scriptblock]$Call) {
    for ($attempt = 1; ; $attempt++) {
        try { return & $Call } catch {
            $status = $_.Exception.Response.StatusCode
            $transient = !$status -or [int]$status -ge 500 -or [int]$status -eq 429
            if (!$transient -or $attempt -ge 20) { throw }
            Write-Warning "ARM call failed ($(if ($status) { [int]$status } else { 'network' })), retry $attempt in 15 s."
            Start-Sleep -Seconds 15
        }
    }
}
$headers = Get-ArmHeaders
$tokenClock = [Diagnostics.Stopwatch]::StartNew()
$uri = "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.Compute/virtualMachines/$vm/runCommands/fci$Phase`?api-version=2024-07-01"
# A managed Run Command is an ARM resource: re-PUTting an identical body is a no-op that returns the
# previous execution's output. The nonce forces a new execution; the start-time check rejects stale views.
$requestedUtc = [DateTime]::UtcNow
$properties = @{
    source = @{ script = "# run $([guid]::NewGuid())`n$payload" }
    protectedParameters = $protected
    asyncExecution = $true
    timeoutInSeconds = 1800
}
$body = @{ location = $config.location; properties = $properties } | ConvertTo-Json -Depth 6
$null = Invoke-ArmRetry { Invoke-RestMethod $uri -Method Put -Headers $headers -ContentType 'application/json' -Body $body }
$deadline = [DateTime]::UtcNow.AddMinutes(31)
do {
    Start-Sleep -Seconds 5
    # Azure CLI can hand out a cached token close to expiry; long phases outlive it.
    if ($tokenClock.Elapsed.TotalMinutes -gt 5) { $headers = Get-ArmHeaders; $tokenClock.Restart() }
    $result = Invoke-ArmRetry { Invoke-RestMethod "$uri&`$expand=instanceView" -Headers $headers }
    $view = $result.properties.instanceView
    if ($view.executionState -in 'Succeeded','Failed','Canceled','TimedOut') { break }
    if ($result.properties.provisioningState -eq 'Failed' -and !$view) {
        throw "Run Command could not provision phase $Phase."
    }
} while ([DateTime]::UtcNow -lt $deadline)
$report = switch ($Phase) {
    { $_ -in 'Exercise','Workload' } { "$HostRole-$Phase-$FirstOrderId.json" }
    Stress { "$HostRole-$Phase-$Label.json" }
    default { "$HostRole-$Phase.json" }
}
$view | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $private $report)
if (!$view.startTime -or ([DateTime]$view.startTime).ToUniversalTime() -lt $requestedUtc.AddMinutes(-2)) {
    throw "Phase $Phase on $HostRole returned a previous execution (started $($view.startTime))."
}
if ($view.executionState -ne 'Succeeded' -or $view.output -notmatch 'FCI_PHASE_OK') {
    $detail = ($view.output -split '\r?\n' | Where-Object { $_ -like 'FCI_PHASE_ERROR:*' }) -join ' '
    throw "Phase $Phase failed on $HostRole ($($view.executionState)). $detail"
}
"Phase $Phase succeeded on $HostRole."
($view.output -replace 'FCI_PHASE_OK', '').Trim()
