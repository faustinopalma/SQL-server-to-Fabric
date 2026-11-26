[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DisplayName,
    [string]$GatewayCidr = '10.0.1.0/28'
)

$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')." }
}
$private = Join-Path (Split-Path $PSScriptRoot) 'private'
$scope = Get-Content -Raw (Join-Path $private 'source.json') | ConvertFrom-Json
$workspace = Get-Content -Raw (Join-Path $private 'workspace.json') | ConvertFrom-Json
$arm = @('-g', $scope.resourceGroup, '--subscription', $scope.subscriptionId)
$vm = Invoke-AzCli vm show @arm -n $scope.vmName -o json | ConvertFrom-Json
$nicId = $vm.networkProfile.networkInterfaces[0].id
$nic = Invoke-AzCli network nic show --ids $nicId -o json | ConvertFrom-Json
$config = $nic.ipConfigurations[0]
if ($config.publicIPAddress) { throw 'The SQL VM NIC must have no public IP.' }
$vnet = ($config.subnet.id -split '/')[8]
$subnet = 'fabric-gateway'
Invoke-AzCli network vnet subnet create @arm --vnet-name $vnet -n $subnet `
    --address-prefixes $GatewayCidr --delegations Microsoft.PowerPlatform/vnetaccesslinks `
    --service-endpoints Microsoft.AzureActiveDirectory Microsoft.Storage -o none

if (!$nic.networkSecurityGroup.id) { throw 'The SQL VM NIC must have an NSG.' }
$nsg = ($nic.networkSecurityGroup.id -split '/')[-1]
Invoke-AzCli network nsg rule create @arm --nsg-name $nsg -n AllowSqlFromFabricGateway `
    --priority 300 --direction Inbound --access Allow --protocol Tcp `
    --source-address-prefixes $GatewayCidr --destination-port-ranges 1433 -o none
Invoke-AzCli network nsg rule create @arm --nsg-name $nsg -n DenySqlFromOtherSources `
    --priority 310 --direction Inbound --access Deny --protocol Tcp --destination-port-ranges 1433 -o none

$token = Invoke-AzCli account get-access-token --subscription $scope.subscriptionId `
    --resource https://api.fabric.microsoft.com --query accessToken -o tsv
$body = @{
    type = 'VirtualNetwork'
    displayName = $DisplayName
    capacityId = $workspace.capacityId
    virtualNetworkAzureResource = @{
        subscriptionId = $scope.subscriptionId
        resourceGroupName = $scope.resourceGroup
        virtualNetworkName = $vnet
        subnetName = $subnet
    }
    inactivityMinutesBeforeSleep = 30
    numberOfMemberGateways = 1
}
$gateway = Invoke-RestMethod https://api.fabric.microsoft.com/v1/gateways -Method Post `
    -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' `
    -Body ($body | ConvertTo-Json -Depth 5)
if (!$gateway.id) { throw 'Fabric did not return a VNet gateway ID.' }
@{ id = $gateway.id; sourceIp = $config.privateIPAddress; subnetCidr = $GatewayCidr } |
    ConvertTo-Json | Set-Content (Join-Path $private 'gateway.json')
$gateway | Select-Object type, numberOfMemberGateways
