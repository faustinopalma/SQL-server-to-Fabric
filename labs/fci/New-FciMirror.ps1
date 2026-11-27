[CmdletBinding()]
param([Parameter(Mandatory)][string]$Prefix)

$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$private = Join-Path $root "private\fci-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$capacity = Get-Content -Raw (Join-Path $root 'private\capacity.json') | ConvertFrom-Json
if ($capacity.subscriptionId -ne $config.subscription) { throw 'Capacity and FCI subscription must match.' }
$originalWorkspace = Get-Content -Raw (Join-Path $root 'private\workspace.json') | ConvertFrom-Json
if (!$originalWorkspace.capacityId) { throw 'The existing Fabric capacity ID is missing.' }
$token = az account get-access-token --subscription $config.subscription `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an access token for the Fabric API.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'

function New-FabricObject([string]$Uri, [hashtable]$Body) {
    $r = Invoke-WebRequest $Uri -Method Post -Headers $headers -ContentType 'application/json' `
        -Body ($Body | ConvertTo-Json -Depth 10)
    if ($r.StatusCode -eq 201) { return ($r.Content | ConvertFrom-Json) }
    if ($r.StatusCode -ne 202) { throw "Unexpected Fabric create response: $($r.StatusCode)." }
    $operation = @($r.Headers['x-ms-operation-id'])[0]
    if (!$operation) { throw 'Fabric did not return an operation ID.' }
    $deadline = [DateTime]::UtcNow.AddMinutes(5)
    do {
        Start-Sleep -Seconds 5
        $status = Invoke-RestMethod "$base/operations/$operation" -Headers $headers
        if ($status.status -eq 'Succeeded') {
            return (Invoke-RestMethod "$base/operations/$operation/result" -Headers $headers)
        }
        if ($status.status -in 'Failed','Canceled') { throw "Fabric create operation $($status.status): $($status.error.errorCode)." }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Fabric create operation timed out.'
}

$workspaceFile = Join-Path $private 'workspace.json'
if (Test-Path $workspaceFile) {
    $workspace = Get-Content -Raw $workspaceFile | ConvertFrom-Json
} else {
    $workspace = New-FabricObject "$base/workspaces" @{ displayName = "$Prefix FCI Lab"; capacityId = $originalWorkspace.capacityId }
    if (!$workspace.id -or $workspace.capacityId -ne $originalWorkspace.capacityId) {
        throw 'Fabric did not return a workspace on the dedicated capacity.'
    }
    $workspace | ConvertTo-Json -Depth 8 | Set-Content $workspaceFile
}
$mirrorFile = Join-Path $private 'mirror.json'
if (Test-Path $mirrorFile) {
    $mirror = Get-Content -Raw $mirrorFile | ConvertFrom-Json
} else {
    $definition = @{ properties = @{
        source = @{ type = 'GenericMirror'; typeProperties = @{} }
        target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
    } } | ConvertTo-Json -Depth 8 -Compress
    $mirror = New-FabricObject "$base/workspaces/$($workspace.id)/mirroredDatabases" @{
        displayName = 'FciOrders'
        definition = @{ parts = @(@{
            path = 'mirroring.json'
            payloadType = 'InlineBase64'
            payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($definition))
        }) }
    }
    if (!$mirror.id) { throw 'Fabric did not return a mirror ID.' }
    $mirror | ConvertTo-Json -Depth 8 | Set-Content $mirrorFile
}
$mirror | Select-Object displayName, type
