[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Prefix,
    [switch]$Remove,
    [string]$PrivateIp = '10.77.0.20'
)

# The FCI subnet has no internet egress. A temporary Marketplace SQL Server 2022 Developer VM
# provides the official setup folder (C:\SQLServerFull), which the nodes copy over SMB.
$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\fci-$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$credential = Import-Clixml (Join-Path $private 'admin.clixml')
$name = "$Prefix-media"
$scope = @('-g', $config.resourceGroup, '--subscription', $config.subscription)

if ($Remove) {
    $vm = az vm show @scope -n $name --query '{os:storageProfile.osDisk.managedDisk.id,nic:networkProfile.networkInterfaces[0].id}' -o json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "Could not read $name." }
    az vm delete @scope -n $name --yes -o none
    if ($LASTEXITCODE -ne 0) { throw "Could not delete $name." }
    az network nic delete --ids $vm.nic -o none
    az disk delete --ids $vm.os --yes -o none
    Remove-Item (Join-Path $private 'media.json') -ErrorAction SilentlyContinue
    "$name removed."
    return
}

az vm create @scope -n $name -l $config.location --size Standard_D2s_v5 `
    --image MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest --vnet-name "$Prefix-vnet" --subnet cluster `
    --private-ip-address $PrivateIp --public-ip-address '""' --nsg '""' --storage-sku StandardSSD_LRS `
    --security-type TrustedLaunch --admin-username $credential.UserName `
    --admin-password $credential.GetNetworkCredential().Password -o none
if ($LASTEXITCODE -ne 0) { throw "Could not create $name." }
@{ name = $name; ip = $PrivateIp } | ConvertTo-Json | Set-Content (Join-Path $private 'media.json')
"$name ready at $PrivateIp."
