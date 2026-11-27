[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    # Selects private\<Lab>-<Prefix>: fci for the failover cluster instance, ag for the availability group listener.
    [ValidateSet('fci','ag')][string]$Lab = 'fci',
    [string]$DisplayName = 'FciNativeMirror',
    [string]$GatewayCidr = '10.77.0.64/28',
    # Defaults to the FCI virtual IP or AG listener IP (ILB frontend). Pass the VNN or listener FQDN to test name resolution through the VNet DNS.
    [string]$Server,
    [switch]$AllowUnencryptedSql,
    [switch]$GatewayOnly,
    # Tables must already have a CDC capture instance readable by the mirror login (see source.sql).
    [string[]]$Tables = @('dbo.Orders', 'dbo.LoadEvents')
)

# Native Fabric mirroring of a SQL Server 2022 FCI or AG listener through a Fabric VNet data gateway.
# Microsoft documents FCI as unsupported for native mirroring; this script exists to test that boundary.
$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')." }
}
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\$Lab-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $private 'workspace.json') | ConvertFrom-Json
if (!$Server) { $Server = $config.sqlIp }
$database = if ($config.database) { $config.database } else { 'FciMirrorLab' }
$arm = @('-g', $config.resourceGroup, '--subscription', $config.subscription)
$vnet = "$Prefix-vnet"
$subnet = 'fabric-gateway'

$existing = az network vnet subnet show @arm --vnet-name $vnet -n $subnet -o json 2>$null | ConvertFrom-Json
if (!$existing) {
    Invoke-AzCli network vnet subnet create @arm --vnet-name $vnet -n $subnet `
        --address-prefixes $GatewayCidr --delegations Microsoft.PowerPlatform/vnetaccesslinks `
        --service-endpoints Microsoft.AzureActiveDirectory Microsoft.Storage -o none
}

$token = Invoke-AzCli account get-access-token --subscription $config.subscription `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'

$gatewayFile = Join-Path $private 'gateway.json'
if (Test-Path $gatewayFile) {
    $gateway = Get-Content -Raw $gatewayFile | ConvertFrom-Json
} else {
    $body = @{
        type = 'VirtualNetwork'
        displayName = "$Prefix-fci-vnet-gateway"
        capacityId = $workspace.capacityId
        virtualNetworkAzureResource = @{
            subscriptionId = $config.subscription
            resourceGroupName = $config.resourceGroup
            virtualNetworkName = $vnet
            subnetName = $subnet
        }
        inactivityMinutesBeforeSleep = 30
        numberOfMemberGateways = 1
    }
    $created = Invoke-RestMethod "$base/gateways" -Method Post -Headers $headers -ContentType 'application/json' `
        -Body ($body | ConvertTo-Json -Depth 5)
    if (!$created.id) { throw 'Fabric did not return a VNet gateway ID.' }
    $gateway = [pscustomobject]@{ id = $created.id; subnetCidr = $GatewayCidr }
    $gateway | ConvertTo-Json | Set-Content $gatewayFile
}
if ($GatewayOnly) {
    Invoke-RestMethod "$base/gateways/$($gateway.id)" -Headers $headers | Select-Object displayName, type, numberOfMemberGateways
    return
}
# Created by the Initialize phase (Invoke-FciGuest.ps1) or the Prepare phase (Invoke-AgGuest.ps1).
$login = Import-Clixml (Join-Path $private 'mirror-login.clixml')

$credentials = @{
    connectionEncryption = if ($AllowUnencryptedSql) { 'NotEncrypted' } else { 'Encrypted' }
    skipTestConnection = $false
    singleSignOnType = 'None'
    credentials = @{
        credentialType = 'Basic'
        username = $login.UserName
        password = $login.GetNetworkCredential().Password
    }
}
$connectionFile = Join-Path $private 'native-connection.json'
if (Test-Path $connectionFile) {
    $connection = Get-Content -Raw $connectionFile | ConvertFrom-Json
    if ($connection.credentialDetails.connectionEncryption -ne $credentials.connectionEncryption) {
        $change = @{ connectivityType = 'VirtualNetworkGateway'; credentialDetails = $credentials } | ConvertTo-Json -Depth 6
        $connection = Invoke-RestMethod "$base/connections/$($connection.id)" -Method Patch -Headers $headers `
            -ContentType 'application/json' -Body $change
        $connection | ConvertTo-Json -Depth 6 | Set-Content $connectionFile
    }
} else {
    $request = @{
        connectivityType = 'VirtualNetworkGateway'
        gatewayId = $gateway.id
        displayName = "$Prefix $($Lab.ToUpperInvariant()) source ($Server)"
        privacyLevel = 'Organizational'
        connectionDetails = @{
            type = 'SQL'
            creationMethod = 'SQL'
            parameters = @(
                @{ dataType = 'Text'; name = 'server'; value = $Server }
                @{ dataType = 'Text'; name = 'database'; value = $database }
            )
        }
        credentialDetails = $credentials
    }
    $connection = Invoke-RestMethod "$base/connections" -Method Post -Headers $headers `
        -ContentType 'application/json' -Body ($request | ConvertTo-Json -Depth 8)
    if (!$connection.id) { throw 'Fabric did not create the SQL connection.' }
    $connection | ConvertTo-Json -Depth 6 | Set-Content $connectionFile
}

$mirrors = "$base/workspaces/$($workspace.id)/mirroredDatabases"
$mirrorFile = Join-Path $private 'native-mirror.json'
if (Test-Path $mirrorFile) {
    $mirror = Get-Content -Raw $mirrorFile | ConvertFrom-Json
} else {
    $definition = @{
        properties = @{
            source = @{ type = 'MSSQL'; typeProperties = @{ connection = $connection.id; database = $database } }
            target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
            mountedTables = @($Tables | ForEach-Object {
                $schema, $table = $_.Split('.', 2)
                @{ source = @{ typeProperties = @{ schemaName = $schema; tableName = $table } } }
            })
        }
    } | ConvertTo-Json -Depth 10 -Compress
    $request = @{
        displayName = $DisplayName
        definition = @{ parts = @(@{
            path = 'mirroring.json'
            payloadType = 'InlineBase64'
            payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($definition))
        }) }
    }
    $create = Invoke-WebRequest $mirrors -Method Post -Headers $headers -ContentType 'application/json' `
        -Body ($request | ConvertTo-Json -Depth 8)
    if ($create.StatusCode -eq 202) {
        $operationId = @($create.Headers['x-ms-operation-id'])[0]
        $deadline = [DateTime]::UtcNow.AddMinutes(10)
        do {
            Start-Sleep -Seconds 10
            $operation = Invoke-RestMethod "$base/operations/$operationId" -Headers $headers
        } while ($operation.status -notin 'Succeeded', 'Failed' -and [DateTime]::UtcNow -lt $deadline)
        if ($operation.status -ne 'Succeeded') { throw "Mirror creation failed: $($operation.error | ConvertTo-Json -Compress)" }
        $mirror = Invoke-RestMethod "$base/operations/$operationId/result" -Headers $headers
    } else {
        $mirror = $create.Content | ConvertFrom-Json
    }
    if (!$mirror.id) { throw 'Fabric did not return a mirrored database ID.' }
    $mirror | ConvertTo-Json -Depth 8 | Set-Content $mirrorFile
}

$item = "$mirrors/$($mirror.id)"
$deadline = [DateTime]::UtcNow.AddMinutes(10)
do {
    $status = Invoke-RestMethod "$item/getMirroringStatus" -Method Post -Headers $headers
    if ($status.status -ne 'Initializing') { break }
    Start-Sleep -Seconds 10
} while ([DateTime]::UtcNow -lt $deadline)
if ($status.status -in 'Initialized', 'Stopped') {
    $null = Invoke-RestMethod "$item/startMirroring" -Method Post -Headers $headers
} elseif ($status.status -notin 'Starting', 'Running') {
    throw "Mirroring entered unexpected status: $($status.status)."
}
$deadline = [DateTime]::UtcNow.AddMinutes(15)
do {
    Start-Sleep -Seconds 10
    $status = Invoke-RestMethod "$item/getMirroringStatus" -Method Post -Headers $headers
    if ($status.status -eq 'Running') { break }
    if ($status.status -notin 'Initialized', 'Starting') { throw "Mirroring entered $($status.status): $($status.error.message)" }
} while ([DateTime]::UtcNow -lt $deadline)
if ($status.status -ne 'Running') { throw 'Mirroring did not become Running.' }
$mirror = Invoke-RestMethod $item -Headers $headers
$mirror | ConvertTo-Json -Depth 8 | Set-Content $mirrorFile
$tables = Invoke-RestMethod "$item/getTablesMirroringStatus" -Method Post -Headers $headers
[pscustomobject]@{ mirror = $status.status; tables = ($tables.data | ForEach-Object { "$($_.sourceSchemaName).$($_.sourceTableName)=$($_.status)" }) -join ', ' }
