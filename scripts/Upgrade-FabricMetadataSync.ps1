[CmdletBinding()]
param([switch]$PreflightOnly)

$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path $PSScriptRoot) 'private'
$mirror = Get-Content -Raw (Join-Path $private 'mirror.json') | ConvertFrom-Json
$capacity = Get-Content -Raw (Join-Path $private 'capacity.json') | ConvertFrom-Json
$token = az account get-access-token --subscription $capacity.subscriptionId `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain a Fabric API token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'
$item = "$base/workspaces/$($mirror.workspaceId)/sqlEndpoints/$($mirror.properties.sqlEndpointProperties.id)"

function Invoke-MetadataOperation([string]$Action) {
    $start = Invoke-WebRequest "$item/$Action" -Method Post -Headers $headers
    if ($start.StatusCode -eq 200) { return ($start.Content | ConvertFrom-Json) }
    if ($start.StatusCode -ne 202) { throw "Unexpected metadata operation HTTP status $($start.StatusCode)." }
    $operationId = @($start.Headers['x-ms-operation-id'])[0]
    if (!$operationId) { throw 'Fabric did not return a metadata operation ID.' }
    $deadline = [DateTime]::UtcNow.AddMinutes(10)
    do {
        Start-Sleep -Seconds 10
        $operation = Invoke-RestMethod "$base/operations/$operationId" -Headers $headers
        if ($operation.status -eq 'Succeeded') {
            return (Invoke-RestMethod "$base/operations/$operationId/result" -Headers $headers)
        }
        if ($operation.status -in 'Failed', 'Canceled') {
            throw "Metadata operation $($operation.status): $($operation.error.message)"
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Metadata operation $Action timed out."
}

$status = Invoke-RestMethod "$item/metadataSyncMigrationStatus" -Headers $headers
if ($status.syncArchitectureVersion -eq 'V2') {
    $status | Select-Object syncArchitectureVersion
    return
}
if ($status.syncArchitectureVersion -ne 'V1') {
    throw "Expected endpoint metadata sync V1; found $($status.syncArchitectureVersion)."
}
$preflight = Invoke-MetadataOperation 'preflightMetadataSyncUpgrade'
$preflight | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $private 'metadata-sync-preflight.json')
if ($PreflightOnly) { $preflight; return }
if ($preflight.eligibleTableCount -ne 1 -or $preflight.ineligibleTableCount -gt 0) {
    throw 'The sole lab table is not eligible for metadata sync V2. Review the private preflight result.'
}
$upgrade = Invoke-MetadataOperation 'upgradeMetadataSync'
$upgrade | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $private 'metadata-sync-upgrade.json')
$status = Invoke-RestMethod "$item/metadataSyncMigrationStatus" -Headers $headers
$status | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $private 'metadata-sync-status.json')
if ($status.syncArchitectureVersion -ne 'V2' -or $upgrade.itemMigrationStatus -ne 'Succeeded') {
    throw 'Fabric did not confirm the metadata sync V2 upgrade.'
}
$status | Select-Object syncArchitectureVersion
