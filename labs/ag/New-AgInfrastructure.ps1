[CmdletBinding()]
param(
    # Prefix of the FCI lab, whose resource group, VNet, domain controller and Fabric gateway are reused.
    [Parameter(Mandatory)][string]$Prefix,
    [string]$VmSize = 'Standard_D2s_v5'
)

# Two Marketplace SQL Server 2022 Developer VMs for an Always On availability group, plus an internal
# load balancer for the listener. SQL Server ships installed, so no media staging is needed.
$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..2] -join ' ')." }
}
$root = Split-Path (Split-Path $PSScriptRoot)
$fciPrivate = Join-Path $root "private\fci-$Prefix"
$private = Join-Path $root "private\ag-$Prefix"
[void](New-Item -ItemType Directory -Force $private)
$fci = Get-Content -Raw (Join-Path $fciPrivate 'deployment.json') | ConvertFrom-Json
# The domain administrator, Fabric workspace and VNet gateway belong to the shared lab.
foreach ($file in 'admin.clixml', 'workspace.json', 'gateway.json') {
    $source = Join-Path $fciPrivate $file
    if ((Test-Path $source) -and !(Test-Path (Join-Path $private $file))) { Copy-Item $source $private }
}
$credential = Import-Clixml (Join-Path $private 'admin.clixml')
$configFile = Join-Path $private 'deployment.json'
if (Test-Path $configFile) {
    $config = Get-Content -Raw $configFile | ConvertFrom-Json
} else {
    # The Fabric login needs the same SID on every replica so the database user maps after a failover.
    $sid = '0x' + (-join ([guid]::NewGuid().ToByteArray() | ForEach-Object { $_.ToString('X2') }))
    $config = [pscustomobject][ordered]@{
        subscription = $fci.subscription; location = $fci.location; resourceGroup = $fci.resourceGroup
        dc = $fci.dc; dcIp = $fci.dcIp; domain = $fci.domain
        nodes = @("$Prefix-ag1", "$Prefix-ag2"); nodeIps = @('10.77.0.21', '10.77.0.22')
        cluster = "$Prefix-agwsfc"; clusterIp = '10.77.0.23'
        agName = 'AgLab'; sqlName = "$Prefix-aglsn"; sqlIp = '10.77.0.24'; probePort = 59998
        database = 'AgMirrorLab'; mirrorLogin = 'fabric_ag_reader'; mirrorLoginSid = $sid
        clusterSubnet = '10.77.0.0/26'; gatewaySubnet = '10.77.0.64/28'
    }
    $config | ConvertTo-Json | Set-Content $configFile
}
$rg = @('-g', $config.resourceGroup, '--subscription', $config.subscription)
$vnet = "$Prefix-vnet"
$lb = "$Prefix-ag-ilb"

if (!(az network lb show @rg -n $lb --query id -o tsv 2>$null)) {
    Invoke-AzCli network lb create @rg -n $lb -l $config.location --sku Standard --vnet-name $vnet --subnet cluster `
        --private-ip-address $config.sqlIp --frontend-ip-name listener --backend-pool-name replicas -o none
    Invoke-AzCli network lb probe create @rg --lb-name $lb -n primary --protocol Tcp --port $config.probePort -o none
    # Floating IP: the packet keeps the listener address, which the primary replica owns as a cluster IP resource.
    Invoke-AzCli network lb rule create @rg --lb-name $lb -n sql --protocol Tcp --frontend-port 1433 `
        --backend-port 1433 --frontend-ip-name listener --backend-pool-name replicas --probe-name primary `
        --enable-floating-ip true --disable-outbound-snat true -o none
}
if (!(az vm availability-set show @rg -n "$Prefix-ag-as" --query id -o tsv 2>$null)) {
    Invoke-AzCli vm availability-set create @rg -n "$Prefix-ag-as" -l $config.location -o none
}
$existing = @(Invoke-AzCli vm list @rg --query '[].name' -o tsv)
for ($i = 0; $i -lt $config.nodes.Count; $i++) {
    $name = $config.nodes[$i]
    if ($name -in $existing) { continue }
    $nic = "$name-nic"
    if (!(az network nic show @rg -n $nic --query id -o tsv 2>$null)) {
        Invoke-AzCli network nic create @rg -n $nic -l $config.location --vnet-name $vnet --subnet cluster `
            --private-ip-address $config.nodeIps[$i] --lb-name $lb --lb-address-pools replicas -o none
    }
    Invoke-AzCli vm create @rg -n $name -l $config.location --size $VmSize `
        --image MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest --nics $nic --availability-set "$Prefix-ag-as" `
        --storage-sku StandardSSD_LRS --security-type TrustedLaunch --admin-username $credential.UserName `
        --admin-password $credential.GetNetworkCredential().Password --no-wait -o none
}
foreach ($name in $config.nodes) { Invoke-AzCli vm wait @rg -n $name --created --timeout 900 --interval 15 }
'Availability group infrastructure provisioned. Continue with Invoke-AgGuest.ps1 -Phase Join.'
