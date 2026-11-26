[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Start', 'Stop')][string]$Action)

$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..1] -join ' ')." }
}
$private = Join-Path (Split-Path $PSScriptRoot) 'private'
$source = Get-Content -Raw (Join-Path $private 'source.json') | ConvertFrom-Json
$capacity = Get-Content -Raw (Join-Path $private 'capacity.json') | ConvertFrom-Json
if ($capacity.subscriptionId -ne $source.subscriptionId) { throw 'The VM and capacity subscriptions differ.' }
$token = Invoke-AzCli account get-access-token --subscription $source.subscriptionId --query accessToken -o tsv
$headers = @{ Authorization = "Bearer $token" }
$base = "https://management.azure.com/subscriptions/$($capacity.subscriptionId)/resourceGroups/$($capacity.resourceGroup)/providers/Microsoft.Fabric/capacities/$($capacity.name)"
$version = '?api-version=2023-11-01'

function Set-CapacityPower([string]$Verb, [string[]]$Expected) {
    $current = Invoke-RestMethod "$base$version" -Headers $headers
    if ($current.properties.state -notin $Expected) {
        $null = Invoke-RestMethod "$base/$Verb$version" -Method Post -Headers $headers
    }
    $deadline = [DateTime]::UtcNow.AddMinutes(10)
    do {
        $current = Invoke-RestMethod "$base$version" -Headers $headers
        if ($current.properties.state -in $Expected -and $current.properties.provisioningState -eq 'Succeeded') {
            return $current.properties.state
        }
        Start-Sleep -Seconds 10
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Fabric capacity did not reach $($Expected -join ' or ') (last state: $($current.properties.state))."
}

$vmArgs = @('-g', $source.resourceGroup, '-n', $source.vmName, '--subscription', $source.subscriptionId)
if ($Action -eq 'Start') {
    $capacityState = Set-CapacityPower 'resume' 'Active'
    Invoke-AzCli vm start @vmArgs -o none
    $expectedVm = 'PowerState/running'
} else {
    try {
        $vms = Invoke-AzCli vm list -g $source.resourceGroup --subscription $source.subscriptionId -o json | ConvertFrom-Json
        if ($vms | Where-Object name -eq $source.vmName) {
            Invoke-AzCli vm deallocate @vmArgs -o none
            $expectedVm = 'PowerState/deallocated'
        }
    } finally {
        $capacityState = Set-CapacityPower 'suspend' @('Paused', 'Suspended')
        Write-Host "Fabric capacity: $capacityState"
    }
}
if ($expectedVm) {
    $status = Invoke-AzCli vm get-instance-view @vmArgs -o json | ConvertFrom-Json
    $vmState = ($status.instanceView.statuses | Where-Object code -like 'PowerState/*').code
    if ($vmState -ne $expectedVm) { throw "Expected $expectedVm; found $vmState." }
} else { $vmState = 'Not deployed' }

$result = [pscustomobject]@{ vm = $vmState; capacity = $capacityState }
$result | ConvertTo-Json | Set-Content (Join-Path $private 'power-state.json')
$result
