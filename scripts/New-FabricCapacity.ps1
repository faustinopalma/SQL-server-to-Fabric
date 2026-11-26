[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$Location,
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z][a-z0-9]{2,62}$')][string]$Name
)

$ErrorActionPreference = 'Stop'
$account = az account show -o json | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or !$account.id -or $account.user.type -ne 'user') {
    throw 'Select the lab subscription and sign in to Azure CLI as the capacity administrator.'
}
$token = az account get-access-token --subscription $account.id --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an ARM token.' }
$headers = @{ Authorization = "Bearer $token" }
$base = "https://management.azure.com/subscriptions/$($account.id)"
$usage = Invoke-RestMethod "$base/providers/Microsoft.Fabric/locations/$Location/usages?api-version=2026-09-01-preview" -Headers $headers
$quota = @($usage.value | Where-Object { $_.name.value -eq 'CapacityQuota' })
if ($quota.Count -ne 1 -or ($quota[0].limit - $quota[0].currentValue -lt 2)) {
    throw "Unable to verify two available Fabric capacity units in $Location."
}

$private = Join-Path (Split-Path $PSScriptRoot) 'private'
[void](New-Item -ItemType Directory -Force $private)
@{ name = $Name; resourceGroup = $ResourceGroup; location = $Location; subscriptionId = $account.id } |
    ConvertTo-Json | Set-Content (Join-Path $private 'capacity.json')
$uri = "$base/resourceGroups/$ResourceGroup/providers/Microsoft.Fabric/capacities/${Name}?api-version=2023-11-01"
$body = @{
    location = $Location
    sku = @{ name = 'F2'; tier = 'Fabric' }
    properties = @{ administration = @{ members = @($account.user.name) } }
    tags = @{ purpose = 'fabric-sql-mirroring-lab' }
} | ConvertTo-Json -Depth 6
$capacity = Invoke-RestMethod -Method Put -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body
$capacity.properties | Select-Object state, provisioningState
