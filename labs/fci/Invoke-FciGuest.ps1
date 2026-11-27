[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][ValidateSet('Domain','Accounts','Join','Cluster','Witness','ShareMedia','CopyMedia','Install','AddNode','Endpoint','Initialize','Exercise','Move')][string]$Phase,
    [Parameter(Mandatory)][ValidateSet('DC','Node1','Node2')][string]$HostRole,
    [switch]$DomainUser,
    [ValidateRange(100,2147483600)][int]$FirstOrderId = 100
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
$vm = switch ($HostRole) { DC { $config.dc } Node1 { $config.nodes[0] } Node2 { $config.nodes[1] } }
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
    $protected += @{ name = 'AnalyticsToken'; value = $analyticsToken }
}
$data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($config | ConvertTo-Json -Compress)))
$code = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($guest))
$payload = @"
param([string]`$AdminPassword,[string]`$ServicePassword,[string]`$AnalyticsToken)
`$ErrorActionPreference = 'Stop'
try {
    `$cfg = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$data')) | ConvertFrom-Json
    & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$code')))) '$Phase' `$cfg '$account' `$AdminPassword '$($service.UserName)' `$ServicePassword `$AnalyticsToken
    'FCI_PHASE_OK'
} catch {
    'FCI_PHASE_ERROR: ' + `$_.Exception.GetBaseException().Message
    exit 1
}
"@
$token = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an Azure management token.' }
$headers = @{ Authorization = "Bearer $token" }
$uri = "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.Compute/virtualMachines/$vm/runCommands/fci$Phase`?api-version=2024-07-01"
$properties = @{
    source = @{ script = $payload }
    protectedParameters = $protected
    asyncExecution = $true
    timeoutInSeconds = 1800
}
if ($DomainUser) {
    $properties.runAsUser = "$netbios\$account"
    $properties.runAsPassword = $credential.GetNetworkCredential().Password
}
$body = @{ location = $config.location; properties = $properties } | ConvertTo-Json -Depth 6
$null = Invoke-RestMethod $uri -Method Put -Headers $headers -ContentType 'application/json' -Body $body
$deadline = [DateTime]::UtcNow.AddMinutes(31)
do {
    Start-Sleep -Seconds 5
    $result = Invoke-RestMethod "$uri&`$expand=instanceView" -Headers $headers
    $view = $result.properties.instanceView
    if ($view.executionState -in 'Succeeded','Failed','Canceled','TimedOut') { break }
    if ($result.properties.provisioningState -eq 'Failed' -and !$view) {
        throw "Run Command could not provision phase $Phase."
    }
} while ([DateTime]::UtcNow -lt $deadline)
$report = if ($Phase -eq 'Exercise') { "$HostRole-$Phase-$FirstOrderId.json" } else { "$HostRole-$Phase.json" }
$view | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $private $report)
if ($view.executionState -ne 'Succeeded' -or $view.output -notmatch 'FCI_PHASE_OK') {
    $detail = ($view.output -split '\r?\n' | Where-Object { $_ -like 'FCI_PHASE_ERROR:*' }) -join ' '
    throw "Phase $Phase failed on $HostRole ($($view.executionState)). $detail"
}
"Phase $Phase succeeded on $HostRole."
