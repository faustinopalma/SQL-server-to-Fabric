[CmdletBinding()]
param(
    [ValidateRange(1, 200)][int]$Cycles = 3,
    [switch]$Fabric,
    [ValidateRange(1, 60)][int]$CdcPollingSeconds,
    [switch]$RepairNetChanges,
    [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$')][string]$GatewayCidr
)

$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')." }
}

$root = Split-Path $PSScriptRoot
$private = Join-Path $root 'private'
$scope = Get-Content -Raw (Join-Path $private 'source.json') | ConvertFrom-Json
$credential = Import-Clixml (Join-Path $private 'vm-admin.clixml')
$commandName = 'FabricLabTest' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$protected = @()
$extraParameters = ''
$prepare = ''
$testArgs = "-Initialize -Cycles $Cycles"
if ($Fabric -and ($GatewayCidr -or $RepairNetChanges)) { throw 'Run source preparation and the Fabric benchmark separately.' }
if ($RepairNetChanges) { $testArgs += ' -RepairNetChanges' }
$encoding = [Text.Encoding]::UTF8
if ($GatewayCidr) {
    $sqlPath = Join-Path $private 'sql-mirror.clixml'
    if (Test-Path $sqlPath) {
        $sqlCredential = Import-Clixml $sqlPath
    } else {
        $secret = ConvertTo-SecureString ('Bb9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
        $sqlCredential = [pscredential]::new('fabric_lab_reader', $secret)
        $sqlCredential | Export-Clixml $sqlPath
    }
    $protected = @(@{ name = 'MirrorPassword'; value = $sqlCredential.GetNetworkCredential().Password })
    $extraParameters = 'param([string]$MirrorPassword)'
    $testArgs += ' -MirrorPassword (ConvertTo-SecureString $MirrorPassword -AsPlainText -Force)'
    $network = [Convert]::ToBase64String($encoding.GetBytes((Get-Content -Raw (Join-Path $PSScriptRoot 'Initialize-SourceNetwork.ps1'))))
    $prepare = "Invoke-Command -ScriptBlock ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$network')))) -ArgumentList '$GatewayCidr'"
}
if ($Fabric) {
    $mirror = Get-Content -Raw (Join-Path $private 'mirror.json') | ConvertFrom-Json
    $sqlToken = Invoke-AzCli account get-access-token --subscription $scope.subscriptionId `
        --resource https://database.windows.net/ --query accessToken -o tsv
    if (!$sqlToken) { throw 'Could not obtain an access token for the Fabric SQL endpoint.' }
    $protected = @(@{ name = 'AnalyticsToken'; value = $sqlToken })
    $extraParameters = 'param([string]$AnalyticsToken)'
    $testArgs = "-Cycles $Cycles -FabricEndpoint '$($mirror.properties.sqlEndpointProperties.connectionString)' " +
        "-MirrorName '$($mirror.displayName.Replace("'", "''"))' " +
        '-FabricToken (ConvertTo-SecureString $AnalyticsToken -AsPlainText -Force)'
}
if ($CdcPollingSeconds) { $testArgs += " -CdcPollingSeconds $CdcPollingSeconds" }
$setup = [Convert]::ToBase64String($encoding.GetBytes((Get-Content -Raw (Join-Path $root 'sql\setup.sql'))))
$test = [Convert]::ToBase64String($encoding.GetBytes((Get-Content -Raw (Join-Path $PSScriptRoot 'Test-Replication.ps1'))))
$payload = @"
$extraParameters
`$ErrorActionPreference = 'Stop'
`$work = Join-Path `$env:TEMP ('fabric-sql-' + [guid]::NewGuid().ToString('N'))
try {
    [void](New-Item -ItemType Directory -Path "`$work\sql", "`$work\scripts")
    [IO.File]::WriteAllBytes("`$work\sql\setup.sql", [Convert]::FromBase64String('$setup'))
    [IO.File]::WriteAllBytes("`$work\scripts\Test-Replication.ps1", [Convert]::FromBase64String('$test'))
    $prepare
    `$report = & "`$work\scripts\Test-Replication.ps1" $testArgs
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(`$report))
} catch {
    'LAB_ERROR:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(`$_.Exception.GetBaseException().Message))
} finally {
    if (Test-Path "`$work\sql\setup.sql") { Remove-Item "`$work\sql\setup.sql" }
    if (Test-Path "`$work\scripts\Test-Replication.ps1") { Remove-Item "`$work\scripts\Test-Replication.ps1" }
    foreach (`$path in "`$work\sql", "`$work\scripts", `$work) {
        if (Test-Path `$path) { Remove-Item `$path }
    }
}
"@

$armToken = Invoke-AzCli account get-access-token --subscription $scope.subscriptionId --query accessToken -o tsv
$headers = @{ Authorization = "Bearer $armToken" }
$uri = "https://management.azure.com/subscriptions/$($scope.subscriptionId)/resourceGroups/$($scope.resourceGroup)/providers/Microsoft.Compute/virtualMachines/$($scope.vmName)/runCommands/${commandName}?api-version=2024-07-01"
$body = @{
    location = $scope.location
    properties = @{
        source = @{ script = $payload }
        runAsUser = $credential.UserName
        runAsPassword = $credential.GetNetworkCredential().Password
        protectedParameters = $protected
        asyncExecution = $true
        timeoutInSeconds = 1200
    }
} | ConvertTo-Json -Depth 6
$null = Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body
$deadline = [DateTime]::UtcNow.AddMinutes(21)
do {
    $result = Invoke-RestMethod -Uri "$uri&`$expand=instanceView" -Headers $headers
    $view = $result.properties.instanceView
    if ($view.executionState -in 'Succeeded', 'Failed', 'Canceled', 'TimedOut') { break }
    if ($result.properties.provisioningState -eq 'Failed' -and !$view) {
        throw 'Azure VM Run Command could not be provisioned.'
    }
    Start-Sleep -Seconds 3
} while ([DateTime]::UtcNow -lt $deadline)
$output = $view.output -replace '\s', ''
if ($output -match '^LAB_ERROR:(.+)$') {
    $detail = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
    throw "SQL test failed: $detail"
}
if ($view.executionState -ne 'Succeeded' -or $view.exitCode -ne 0) {
    throw "SQL test failed ($($view.executionState)): $($view.error)"
}
$decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($output))
$report = $decoded | ConvertFrom-Json
$expected = if ($Fabric) { 'Fabric SQL analytics endpoint' } else { 'Source CDC' }
if ($report.measurement -ne $expected -or $report.retainedOrders -ne $Cycles) {
    throw 'Unexpected SQL validation report.'
}
foreach ($operation in 'INSERT', 'UPDATE', 'DELETE') {
    $metric = @($report.operations | Where-Object operation -eq $operation)
    $samples = if ($operation -eq 'INSERT') { 2 * $Cycles } else { $Cycles }
    if ($metric.Count -ne 1 -or $metric[0].samples -ne $samples -or $null -eq $metric[0].p95Ms) {
        throw "Unexpected report metrics for $operation."
    }
}
$file = if ($Fabric) { 'fabric-benchmark-result.json' } else { 'source-smoke-result.json' }
$report | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $private "$($report.runId)-$file")
$report | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $private $file)
$report
