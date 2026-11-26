[CmdletBinding()]
param([Parameter(Mandatory)][string]$DisplayName)

$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path $PSScriptRoot) 'private'
$capacity = Get-Content -Raw (Join-Path $private 'capacity.json') | ConvertFrom-Json
$token = az account get-access-token --subscription $capacity.subscriptionId `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain a Fabric API token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = 'https://api.fabric.microsoft.com/v1'
$deadline = [DateTime]::UtcNow.AddMinutes(10)
do {
    $next = "$base/capacities"
    do {
        $page = Invoke-RestMethod $next -Headers $headers
        $active = $page.value | Where-Object { $_.displayName -eq $capacity.name -and $_.state -eq 'Active' }
        $next = $page.continuationUri
    } until ($active -or !$next)
    if ($active) { break }
    Start-Sleep -Seconds 10
} while ([DateTime]::UtcNow -lt $deadline)
if (!$active.id) { throw 'The dedicated capacity did not become visible and active in Fabric.' }
$body = @{ displayName = $DisplayName; capacityId = $active.id; description = 'SQL Server CDC mirroring latency lab.' }
$workspace = Invoke-RestMethod "$base/workspaces" -Method Post -Headers $headers `
    -ContentType 'application/json' -Body ($body | ConvertTo-Json)
if ($workspace.capacityId -ne $active.id) { throw 'The workspace was not assigned to the dedicated capacity.' }
$workspace | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $private 'workspace.json')
$workspace | Select-Object type, capacityRegion
