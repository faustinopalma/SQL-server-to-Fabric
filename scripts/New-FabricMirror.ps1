[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DisplayName,
    [switch]$AllowUnencryptedSql
)

$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path $PSScriptRoot) 'private'
$scope = Get-Content -Raw (Join-Path $private 'source.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $private 'workspace.json') | ConvertFrom-Json
$gateway = Get-Content -Raw (Join-Path $private 'gateway.json') | ConvertFrom-Json
$credential = Import-Clixml (Join-Path $private 'sql-mirror.clixml')
$token = az account get-access-token --subscription $scope.subscriptionId `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain a Fabric API token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'

$database = 'FabricMirrorLab'
$credentials = @{
    connectionEncryption = if ($AllowUnencryptedSql) { 'NotEncrypted' } else { 'Encrypted' }
    skipTestConnection = $false
    singleSignOnType = 'None'
    credentials = @{
        credentialType = 'Basic'
        username = $credential.UserName
        password = $credential.GetNetworkCredential().Password
    }
}
$connectionFile = Join-Path $private 'connection.json'
if (Test-Path $connectionFile) {
    $connection = Get-Content -Raw $connectionFile | ConvertFrom-Json
    if ($connection.gatewayId -ne $gateway.id) { throw 'Saved SQL connection uses a different gateway.' }
    if ($connection.credentialDetails.connectionEncryption -ne $credentials.connectionEncryption) {
        $change = @{ connectivityType = 'VirtualNetworkGateway'; credentialDetails = $credentials } | ConvertTo-Json -Depth 6
        $connection = Invoke-RestMethod "$base/connections/$($connection.id)" -Method Patch -Headers $headers `
            -ContentType 'application/json' -Body $change
        if (!$connection.id) { throw 'Fabric did not update the SQL connection.' }
        $connection | ConvertTo-Json -Depth 6 | Set-Content $connectionFile
    }
} else {
    $connectionRequest = @{
        connectivityType = 'VirtualNetworkGateway'
        gatewayId = $gateway.id
        displayName = "$DisplayName source"
        privacyLevel = 'Organizational'
        connectionDetails = @{
            type = 'SQL'
            creationMethod = 'SQL'
            parameters = @(
                @{ dataType = 'Text'; name = 'server'; value = $gateway.sourceIp }
                @{ dataType = 'Text'; name = 'database'; value = $database }
            )
        }
        credentialDetails = $credentials
    }
    $connection = Invoke-RestMethod "$base/connections" -Method Post -Headers $headers `
        -ContentType 'application/json' -Body ($connectionRequest | ConvertTo-Json -Depth 8)
    if (!$connection.id) { throw 'Fabric did not create the SQL connection.' }
    $connection | ConvertTo-Json -Depth 6 | Set-Content $connectionFile
}

$mirrors = "$base/workspaces/$($workspace.id)/mirroredDatabases"
$mirrorFile = Join-Path $private 'mirror.json'
if (Test-Path $mirrorFile) {
    $mirror = Get-Content -Raw $mirrorFile | ConvertFrom-Json
    if ($mirror.workspaceId -ne $workspace.id -or $mirror.displayName -ne $DisplayName) {
        throw 'Saved mirror belongs to a different workspace or has a different display name.'
    }
} else {
    $definition = @{
        properties = @{
            source = @{ type = 'MSSQL'; typeProperties = @{ connection = $connection.id; database = $database } }
            target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
            mountedTables = @(@{ source = @{ typeProperties = @{ schemaName = 'dbo'; tableName = 'Orders' } } })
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
    $create = Invoke-WebRequest "$mirrors" -Method Post -Headers $headers `
        -ContentType 'application/json' -Body ($request | ConvertTo-Json -Depth 8)
    if ($create.StatusCode -eq 202) {
        $operationId = @($create.Headers['x-ms-operation-id'])[0]
        if (!$operationId) { throw 'Fabric create operation returned no ID.' }
        $deadline = [DateTime]::UtcNow.AddMinutes(10)
        do {
            Start-Sleep -Seconds 10
            $operation = Invoke-RestMethod "$base/operations/$operationId" -Headers $headers
            if ($operation.status -in 'Succeeded', 'Failed') { break }
        } while ([DateTime]::UtcNow -lt $deadline)
        if ($operation.status -ne 'Succeeded') {
            throw "Mirrored database creation did not succeed: $($operation.error | ConvertTo-Json -Compress)"
        }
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
$deadline = [DateTime]::UtcNow.AddMinutes(12)
do {
    Start-Sleep -Seconds 10
    $status = Invoke-RestMethod "$item/getMirroringStatus" -Method Post -Headers $headers
    if ($status.status -eq 'Running') { break }
    if ($status.status -notin 'Initialized', 'Starting') {
        throw "Mirroring entered $($status.status): $($status.error.message)"
    }
} while ([DateTime]::UtcNow -lt $deadline)
if ($status.status -ne 'Running') { throw 'Mirroring did not become Running.' }

$mirror = Invoke-RestMethod $item -Headers $headers
$mirror | ConvertTo-Json -Depth 8 | Set-Content $mirrorFile
$status | Select-Object status
