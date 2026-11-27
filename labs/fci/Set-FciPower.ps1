[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [Parameter(Mandatory)][ValidateSet('Start','Stop')][string]$Action,
    # fci powers the FCI nodes, ag the availability group replicas; both include the shared domain controller.
    [ValidateSet('fci','ag')][string]$Lab = 'fci',
    [switch]$CapacityOnly
)

$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\$Lab-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
if ($CapacityOnly) {
    $capacity = Get-Content -Raw (Join-Path (Split-Path $private) 'capacity.json') | ConvertFrom-Json
    if ($capacity.subscriptionId -ne $config.subscription) { throw 'Capacity and FCI subscription must match.' }
    $token = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain an Azure management token.' }
    $headers = @{ Authorization = "Bearer $token" }
    $base = "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($capacity.resourceGroup)/providers/Microsoft.Fabric/capacities/$($capacity.name)"
    $version = '?api-version=2023-11-01'
    $operation, $expected = if ($Action -eq 'Start') { 'resume', @('Active') } else { 'suspend', @('Paused','Suspended') }
    $state = (Invoke-RestMethod "$base$version" -Headers $headers).properties.state
    if ($state -notin $expected) {
        $null = Invoke-RestMethod "$base/$operation$version" -Method Post -Headers $headers
        $deadline = [DateTime]::UtcNow.AddMinutes(8)
        do {
            Start-Sleep -Seconds 8
            $state = (Invoke-RestMethod "$base$version" -Headers $headers).properties.state
        } while ($state -notin $expected -and [DateTime]::UtcNow -lt $deadline)
    }
    if ($state -notin $expected) { throw "Fabric capacity remained $state." }
    "Fabric capacity: $state"
    return
}
$vms = if ($Action -eq 'Start') { @($config.dc) + $config.nodes } else { @($config.nodes) + $config.dc }
$verb = if ($Action -eq 'Start') { 'start' } else { 'deallocate' }
$expected = if ($Action -eq 'Start') { 'PowerState/running' } else { 'PowerState/deallocated' }
$errors = foreach ($vm in $vms) {
    $scope = @('-g', $config.resourceGroup, '-n', $vm, '--subscription', $config.subscription)
    & az vm $verb @scope -o none
    if ($LASTEXITCODE -ne 0) { "$vm could not $verb."; continue }
    $result = & az vm get-instance-view @scope -o json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $expected -notin $result.instanceView.statuses.code) {
        "$vm did not report $expected."
    } else {
        Write-Host "$vm`: $expected"
    }
}
if ($errors) { throw ($errors -join ' ') }
