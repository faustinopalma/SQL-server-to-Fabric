[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'fmnst',
    [string]$Location = 'swedencentral',
    [string]$VmSize = 'Standard_E16s_v5',
    [ValidateRange(256,4096)][int]$DataDiskGb = 1024
)

# One Azure VM with nested virtualization hosts the simulated datacenter. The host subnet keeps
# default outbound access so that guests reach Azure Arc, Fabric and the download sites through NAT.
$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')." }
}

$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\nested-$Prefix"
[void](New-Item -ItemType Directory -Force $private)
$subscription = Invoke-AzCli account show --query id -o tsv
$tenant = Invoke-AzCli account show --query tenantId -o tsv
$credentialFile = Join-Path $private 'admin.clixml'
if (!(Test-Path $credentialFile)) {
    $password = ConvertTo-SecureString ('Ab9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    [pscredential]::new('nestadmin', $password) | Export-Clixml $credentialFile
}
$credential = Import-Clixml $credentialFile
$group = "$Prefix-rg"
$vnet = "$Prefix-vnet"
$name = "$Prefix-host"
$config = [ordered]@{
    subscription = $subscription; tenant = $tenant; location = $Location; resourceGroup = $group
    host = $name; hostIp = '10.78.0.4'; domain = 'onprem.test'; netbios = 'ONPREM'
}
$configFile = Join-Path $private 'deployment.json'
if (Test-Path $configFile) {
    $prior = Get-Content -Raw $configFile | ConvertFrom-Json
    foreach ($p in $prior.PSObject.Properties) { if (!$config.Contains($p.Name)) { $config[$p.Name] = $p.Value } }
}
$config | ConvertTo-Json -Depth 5 | Set-Content $configFile
$rg = @('-g', $group, '--subscription', $subscription)

Invoke-AzCli group create -n $group -l $Location --subscription $subscription --tags purpose=fabric-nested-lab -o none
Invoke-AzCli network vnet create @rg -n $vnet -l $Location --address-prefixes 10.78.0.0/24 `
    --subnet-name host --subnet-prefixes 10.78.0.0/26 -o none
Invoke-AzCli network vnet subnet update @rg --vnet-name $vnet -n host --default-outbound-access true -o none
if (!(az vm show @rg -n $name --query id -o tsv 2>$null)) {
    Invoke-AzCli network nic create @rg -n "$name-nic" -l $Location --vnet-name $vnet --subnet host `
        --private-ip-address $config.hostIp -o none
    Invoke-AzCli vm create @rg -n $name -l $Location --size $VmSize `
        --image MicrosoftWindowsServer:WindowsServer:2022-datacenter-g2:latest --nics "$name-nic" `
        --os-disk-size-gb 256 --storage-sku Premium_LRS --security-type TrustedLaunch `
        --data-disk-sizes-gb $DataDiskGb --data-disk-caching ReadOnly `
        --admin-username $credential.UserName --admin-password $credential.GetNetworkCredential().Password -o none
}
"Nested host $name ready at $($config.hostIp)."
