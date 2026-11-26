[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$Location,
    [Parameter(Mandatory)][string]$VmName,
    [string]$Size = 'Standard_D2s_v5'
)

$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    & az @args
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: $($args[0..1] -join ' ')." }
}

$private = Join-Path (Split-Path $PSScriptRoot) 'private'
[void](New-Item -ItemType Directory -Force $private)
$account = Invoke-AzCli account show -o json | ConvertFrom-Json
$scope = @{
    subscriptionId = $account.id
    tenantId = $account.tenantId
    resourceGroup = $ResourceGroup
    location = $Location
    vmName = $VmName
}
$scopePath = Join-Path $private 'source.json'
$credentialPath = Join-Path $private 'vm-admin.clixml'
$image = 'MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest'
if (Test-Path $scopePath) {
    $previous = Get-Content -Raw $scopePath | ConvertFrom-Json
    foreach ($key in $scope.Keys) {
        if ($scope[$key] -ne $previous.$key) { throw "Existing private source configuration differs on $key." }
    }
}
if (Test-Path $credentialPath) {
    $credential = Import-Clixml $credentialPath
} else {
    $secret = ConvertTo-SecureString ('Aa9-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    $credential = [pscredential]::new('labadmin', $secret)
    $credential | Export-Clixml $credentialPath
}
$scope | ConvertTo-Json | Set-Content $scopePath

if ((Invoke-AzCli group exists -n $ResourceGroup --subscription $account.id -o tsv) -eq 'false') {
    Invoke-AzCli group create -n $ResourceGroup -l $Location --subscription $account.id -o none
}
Invoke-AzCli vm create -g $ResourceGroup -n $VmName -l $Location --subscription $account.id `
    --image $image --size $Size --storage-sku StandardSSD_LRS --security-type TrustedLaunch `
    --admin-username $credential.UserName --admin-password $credential.GetNetworkCredential().Password --nsg-rule NONE `
    --public-ip-address '""' --tags purpose=fabric-sql-mirroring-lab -o none
