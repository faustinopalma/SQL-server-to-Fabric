[CmdletBinding()]
param(
    [ValidateSet('22', '25')][string]$Instance = '22',
    [string]$Prefix = 'fmnst',
    [string]$DisplayName,
    [string[]]$Tables = @('dbo.Orders', 'dbo.LoadEvents'),
    [string]$Database = 'FciMirrorLab',
    # Overrides the FCI network name, for example the AG listener (AGL22.onprem.test,14334) or a replica (SQL22B.onprem.test,14333).
    [string]$Server,
    # Suffix for the private connection and mirror files, so test mirrors don't overwrite the main ones.
    [string]$Tag = '',
    [string]$LoginFile = 'mirror-login.clixml',
    [ValidateSet('Basic', 'Windows')][string]$CredentialType = 'Basic',
    [ValidateSet('Encrypted', 'NotEncrypted')][string]$Encryption = 'Encrypted',
    [switch]$ConnectionOnly
)

# Native Fabric mirroring of a nested-lab FCI through the on-premises data gateway cluster (GW01, GW02).
# The connection uses the FCI network name, so the gateway resolves it through the lab domain DNS.
$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\nested-$Prefix"
$gateway = Get-Content -Raw (Join-Path $private 'gateway.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $root 'private\fci-fmfci\workspace.json') | ConvertFrom-Json
$port = @{ '22' = 14331; '25' = 14332 }[$Instance]
$server = if ($Server) { $Server } else { "SQL$Instance.onprem.test,$port" }
if (!$DisplayName) { $DisplayName = "NestedFci$Instance$Tag" }

$token = az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0) { throw 'Could not get a Fabric token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'

. (Join-Path $PSScriptRoot 'GatewayCredential.ps1')

$connectionFile = Join-Path $private "connection$Instance$Tag.json"
if (Test-Path $connectionFile) {
    $connection = Get-Content -Raw $connectionFile | ConvertFrom-Json
} else {
    $login = Import-Clixml (Join-Path $private $LoginFile)
    $user = if ($CredentialType -eq 'Windows' -and $login.UserName -notmatch '\\') { "ONPREM\$($login.UserName)" } else { $login.UserName }
    $members = (Invoke-RestMethod "$base/gateways/$($gateway.gatewayClusterId)/members" -Headers $headers).value
    $request = @{
        connectivityType = 'OnPremisesGateway'
        gatewayId = $gateway.gatewayClusterId
        displayName = "$Prefix nested FCI SQL$Instance ($server) $Database$Tag"
        privacyLevel = 'Organizational'
        connectionDetails = @{
            type = 'SQL'
            creationMethod = 'SQL'
            parameters = @(
                @{ dataType = 'Text'; name = 'server'; value = $server }
                @{ dataType = 'Text'; name = 'database'; value = $Database }
            )
        }
        credentialDetails = @{
            connectionEncryption = $Encryption
            skipTestConnection = $false
            singleSignOnType = 'None'
            credentials = New-GatewayCredentials $members $user $login.GetNetworkCredential().Password $CredentialType
        }
    }
    $connection = Invoke-RestMethod "$base/connections" -Method Post -Headers $headers -ContentType 'application/json' `
        -Body ($request | ConvertTo-Json -Depth 10)
    if (!$connection.id) { throw 'Fabric did not create the gateway connection.' }
    $connection | ConvertTo-Json -Depth 6 | Set-Content $connectionFile
}
if ($ConnectionOnly) { return $connection | Select-Object id, displayName, connectivityType, gatewayId }

$mirrors = "$base/workspaces/$($workspace.id)/mirroredDatabases"
$mirrorFile = Join-Path $private "mirror$Instance$Tag.json"
if (Test-Path $mirrorFile) {
    $mirror = Get-Content -Raw $mirrorFile | ConvertFrom-Json
} else {
    $definition = @{
        properties = @{
            # Fabric validates the source version against the type: MSSQL covers 2016-2022 only.
            source = @{ type = $(if ($Instance -eq '25') { 'SqlServer2025' } else { 'MSSQL' }); typeProperties = @{ connection = $connection.id; database = $Database } }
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
            path = 'mirroring.json'; payloadType = 'InlineBase64'
            payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($definition))
        }) }
    }
    $create = Invoke-WebRequest $mirrors -Method Post -Headers $headers -ContentType 'application/json' -Body ($request | ConvertTo-Json -Depth 8)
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
