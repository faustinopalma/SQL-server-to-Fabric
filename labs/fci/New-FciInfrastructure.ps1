[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix,
    [string]$Location = 'swedencentral',
    [string]$VmSize = 'Standard_D2s_v5',
    [switch]$UseDefaultOutbound
)

$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..1] -join ' ')." }
}

$private = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "private\fci-$Prefix"
[void](New-Item -ItemType Directory -Force $private)
$subscription = Invoke-AzCli account show --query id -o tsv
$credentialFile = Join-Path $private 'admin.clixml'
if (Test-Path $credentialFile) {
    $credential = Import-Clixml $credentialFile
} else {
    $password = ConvertTo-SecureString ('Ab9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    $credential = [pscredential]::new('fcilabadmin', $password)
    $credential | Export-Clixml $credentialFile
}
$group = "$Prefix-fci-rg"
$vnet = "$Prefix-vnet"
$subnet = 'cluster'
$lb = "$Prefix-ilb"
$disk = "$Prefix-sql-shared"
$nodes = @("$Prefix-s1", "$Prefix-s2")
$dc = "$Prefix-dc"
$config = [ordered]@{
    subscription = $subscription; location = $Location; resourceGroup = $group
    dc = $dc; nodes = $nodes; cluster = "$Prefix-wsfc"; sqlName = "$Prefix-sql"
    domain = "$Prefix.test"; dcIp = '10.77.0.4'
    clusterIp = '10.77.0.10'; sqlIp = '10.77.0.11'
}
$configFile = Join-Path $private 'deployment.json'
if (Test-Path $configFile) {
    $prior = Get-Content -Raw $configFile | ConvertFrom-Json
    if ($prior.subscription -ne $subscription -or $prior.location -ne $Location) {
        throw 'The saved FCI deployment belongs to a different subscription or region.'
    }
}
$config | ConvertTo-Json | Set-Content $configFile
$rg = @('-g', $group, '--subscription', $subscription)

Invoke-AzCli group create -n $group -l $Location --subscription $subscription --tags purpose=fabric-fci-lab -o none
Invoke-AzCli network vnet create @rg -n $vnet -l $Location --address-prefixes 10.77.0.0/24 `
    --subnet-name $subnet --subnet-prefixes 10.77.0.0/26 -o none
if ($UseDefaultOutbound) {
    Invoke-AzCli network vnet subnet update @rg --vnet-name $vnet -n $subnet --default-outbound-access true -o none
} else {
    Invoke-AzCli network public-ip create @rg -n "$Prefix-egress-ip" -l $Location --sku Standard -o none
    Invoke-AzCli network nat gateway create @rg -n "$Prefix-egress" -l $Location `
        --public-ip-addresses "$Prefix-egress-ip" -o none
    Invoke-AzCli network vnet subnet update @rg --vnet-name $vnet -n $subnet `
        --default-outbound-access false --nat-gateway "$Prefix-egress" -o none
}
Invoke-AzCli network lb create @rg -n $lb -l $Location --sku Standard --vnet-name $vnet --subnet $subnet `
    --private-ip-address $config.sqlIp --frontend-ip-name sql --backend-pool-name sqlnodes -o none
Invoke-AzCli network lb probe create @rg --lb-name $lb -n primary --protocol Tcp --port 59999 -o none
Invoke-AzCli network lb rule create @rg --lb-name $lb -n sql --protocol Tcp --frontend-port 1433 `
    --backend-port 1433 --frontend-ip-name sql --backend-pool-name sqlnodes --probe-name primary `
    --enable-floating-ip true --disable-outbound-snat true -o none
Invoke-AzCli vm availability-set create @rg -n "$Prefix-as" -l $Location -o none

$existing = @(Invoke-AzCli vm list @rg --query '[].name' -o tsv)
$hosts = @($dc) + $nodes
for ($i = 0; $i -lt $hosts.Count; $i++) {
    $name = $hosts[$i]
    if ($name -in $existing) { continue }
    $nic = "$name-nic"
    Invoke-AzCli network nic create @rg -n $nic -l $Location --vnet-name $vnet --subnet $subnet `
        --private-ip-address "10.77.0.$(4 + $i)" -o none
    $image = 'MicrosoftWindowsServer:WindowsServer:2022-datacenter-g2:latest'
    $extra = @()
    if ($i -gt 0) {
        $extra = @('--availability-set', "$Prefix-as")
        Invoke-AzCli network nic ip-config address-pool add @rg --nic-name $nic -n ipconfig1 `
            --lb-name $lb --address-pool sqlnodes -o none
    }
    Invoke-AzCli vm create @rg -n $name -l $Location --size $VmSize --image $image --nics $nic @extra `
        --storage-sku StandardSSD_LRS --security-type TrustedLaunch --admin-username $credential.UserName `
        --admin-password $credential.GetNetworkCredential().Password --no-wait -o none
}
foreach ($name in $hosts) { Invoke-AzCli vm wait @rg -n $name --created --timeout 720 --interval 10 }
Invoke-AzCli disk create @rg -n $disk -l $Location --sku Premium_LRS --size-gb 256 --max-shares 2 -o none
foreach ($node in $nodes) {
    $attached = @(Invoke-AzCli vm show @rg -n $node --query 'storageProfile.dataDisks[].name' -o tsv)
    if ($disk -notin $attached) {
        Invoke-AzCli vm disk attach @rg --vm-name $node -n $disk --lun 1 --caching None -o none
    }
}
Invoke-AzCli network vnet update @rg -n $vnet --dns-servers $config.dcIp -o none
'FCI infrastructure provisioned. Continue with Windows clustering and SQL Server Setup.'
