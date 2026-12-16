[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'fmnst',
    [Parameter(Mandatory)][string]$Phase,
    # Extra non-secret values for the phase (merged into the configuration object).
    [hashtable]$Data = @{},
    # Extra secret values for the phase (sent as a protected parameter).
    [hashtable]$Secret = @{},
    [ValidateRange(5,180)][int]$TimeoutMinutes = 90
)

# Runs one phase of NestedHost.ps1 on the nested host through a managed Run Command (SYSTEM).
# The host drives the guests with PowerShell Direct, so no guest needs a route from the runner.
$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\nested-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
function Get-LabCredential([string]$File, [string]$User, [string]$Seed) {
    $path = Join-Path $private $File
    if (!(Test-Path $path)) {
        $pw = ConvertTo-SecureString ($Seed + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
        [pscredential]::new($User, $pw) | Export-Clixml $path
    }
    Import-Clixml $path
}
$guestAdmin = Get-LabCredential 'guest-admin.clixml' 'Administrator' 'Gd7-'
$sql22 = Get-LabCredential 'svc-sql22.clixml' 'svc-sql22' 'Sv2-'
$sql25 = Get-LabCredential 'svc-sql25.clixml' 'svc-sql25' 'Sv5-'
$sa = Get-LabCredential 'sa.clixml' 'sa' 'Sa8-'
$mirrorLogin = Get-LabCredential 'mirror-login.clixml' 'fabric_reader' 'Mr6-'
$winLogin = Get-LabCredential 'win-login.clixml' 'fabric-win' 'Wn4-'
$secrets = @{
    admin = $guestAdmin.GetNetworkCredential().Password
    sql22 = $sql22.GetNetworkCredential().Password
    sql25 = $sql25.GetNetworkCredential().Password
    sa = $sa.GetNetworkCredential().Password
    mirror = $mirrorLogin.GetNetworkCredential().Password
    win = $winLogin.GetNetworkCredential().Password
}
foreach ($k in $Secret.Keys) { $secrets[$k] = $Secret[$k] }
foreach ($k in $Data.Keys) { $config | Add-Member -NotePropertyName $k -NotePropertyValue $Data[$k] -Force }
$config | Add-Member -NotePropertyName mirrorLogin -NotePropertyValue $mirrorLogin.UserName -Force
$files = [ordered]@{}
foreach ($f in 'source22.sql','source25.sql','NestedWorkload.ps1') {
    $path = Join-Path $PSScriptRoot $f
    if (Test-Path $path) { $files[[IO.Path]::GetFileNameWithoutExtension($f)] = Get-Content -Raw $path }
}
$config | Add-Member -NotePropertyName files -NotePropertyValue $files -Force

$configText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Depth 6 -Compress)))
$code = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((Get-Content -Raw (Join-Path $PSScriptRoot 'NestedHost.ps1'))))
$payload = @"
param([string]`$Secrets)
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$out = [Collections.Generic.List[object]]::new()
try {
    `$cfg = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$configText')) | ConvertFrom-Json
    `$sec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(`$Secrets)) | ConvertFrom-Json
    & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$code')))) '$Phase' `$cfg `$sec 2>&1 | ForEach-Object { `$out.Add(`$_) }
    `$out | Out-String -Width 220
    'NESTED_PHASE_OK'
} catch {
    # Keep the output produced before the failure; it shows which step failed.
    `$out | Out-String -Width 220
    'NESTED_PHASE_ERROR: ' + `$_.Exception.GetBaseException().Message + ' @ ' + `$_.InvocationInfo.PositionMessage
    exit 1
}
"@
$secretText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($secrets | ConvertTo-Json -Compress)))

function Get-ArmHeaders {
    $token = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an Azure management token.' }
    @{ Authorization = "Bearer $token" }
}
$headers = Get-ArmHeaders
$tokenClock = [Diagnostics.Stopwatch]::StartNew()
$uri = "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.Compute/virtualMachines/$($config.host)/runCommands/nested$Phase`?api-version=2024-07-01"
# A managed Run Command is an ARM resource: the nonce forces a new execution of an identical body.
$requestedUtc = [DateTime]::UtcNow
$body = @{
    location = $config.location
    properties = @{
        source = @{ script = "# run $([guid]::NewGuid())`n$payload" }
        protectedParameters = @(@{ name = 'Secrets'; value = $secretText })
        asyncExecution = $true
        timeoutInSeconds = $TimeoutMinutes * 60
    }
} | ConvertTo-Json -Depth 6
$null = Invoke-RestMethod $uri -Method Put -Headers $headers -ContentType 'application/json' -Body $body
$deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes + 3)
do {
    Start-Sleep -Seconds 10
    if ($tokenClock.Elapsed.TotalMinutes -gt 5) { $headers = Get-ArmHeaders; $tokenClock.Restart() }
    $result = Invoke-RestMethod "$uri&`$expand=instanceView" -Headers $headers
    $view = $result.properties.instanceView
    if ($view.executionState -in 'Succeeded','Failed','Canceled','TimedOut') { break }
    if ($result.properties.provisioningState -eq 'Failed' -and !$view) { throw "Run Command could not provision phase $Phase." }
} while ([DateTime]::UtcNow -lt $deadline)
$logs = Join-Path $private 'runs'
[void](New-Item -ItemType Directory -Force $logs)
$view | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $logs "$Phase-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).json")
if (!$view.startTime -or ([DateTime]$view.startTime).ToUniversalTime() -lt $requestedUtc.AddMinutes(-2)) {
    throw "Phase $Phase returned a previous execution (started $($view.startTime))."
}
$output = ($view.output -replace 'NESTED_PHASE_OK', '').Trim()
if ($view.executionState -ne 'Succeeded' -or $view.output -notmatch 'NESTED_PHASE_OK') {
    $output
    if ($view.error) { $view.error }
    throw "Phase $Phase failed ($($view.executionState))."
}
$output
