# Manual setup: standalone SQL Server VM

This guide builds the simplest lab: one SQL Server 2022 VM without a public IP address, mirrored to Fabric through a
VNet data gateway. Read [the conventions and helpers](README.md) first and define the helper functions in the session.

```powershell
$rg = 'fabric-sql-lab-rg'; $loc = 'swedencentral'; $vm = 'fabric-sql-vm'
$capacity = 'fabricsqllabf2'; $upn = az account show --query user.name -o tsv
$adminPassword = '<password>'      # local administrator of the VM
$mirrorPassword = '<password>'     # SQL login used by the Fabric connection
```

## Step 1: Resource group and SQL Server VM

![Step 1](img/standalone-step01.svg)

**Creates:** the resource group; a VNet `10.0.0.0/16` with the default subnet `10.0.0.0/24`; an NSG on the NIC with
no inbound rule; the VM with SQL Server 2022 Developer on Windows Server 2022 and no public IP address.

```powershell
az provider register --namespace Microsoft.Compute
az provider register --namespace Microsoft.Network
az provider register --namespace Microsoft.Fabric
az provider register --namespace Microsoft.PowerPlatform

az group create -n $rg -l $loc --tags purpose=fabric-sql-mirroring-lab -o none
az vm create -g $rg -n $vm -l $loc `
    --image MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest --size Standard_D2s_v5 `
    --storage-sku StandardSSD_LRS --security-type TrustedLaunch `
    --admin-username labadmin --admin-password $adminPassword `
    --nsg-rule NONE --public-ip-address '""' --tags purpose=fabric-sql-mirroring-lab -o none
```

The empty `--public-ip-address` keeps the VM private. `az vm create` names the VNet `${vm}VNET`, the subnet
`${vm}Subnet` and the NSG `${vm}NSG`.

**Check:** `az vm show -g $rg -n $vm -d --query '{state:powerState, ip:privateIps, public:publicIps}'` shows a running
VM with only a private address.

Automated by [New-SourceVm.ps1](../../scripts/New-SourceVm.ps1).

## Step 2: Fabric capacity

![Step 2](img/standalone-step02.svg)

**Creates:** an F2 Fabric capacity with the signed-in user as capacity administrator.

F2 needs two free capacity units of the regional Fabric quota:

```powershell
$base = "https://management.azure.com/subscriptions/$sub"
az rest --url "$base/providers/Microsoft.Fabric/locations/$loc/usages?api-version=2026-09-01-preview" `
    --query "value[?name.value=='CapacityQuota'].{limit:limit, used:currentValue}"

$body = @{ location = $loc; sku = @{ name = 'F2'; tier = 'Fabric' }
           properties = @{ administration = @{ members = @($upn) } } } | ConvertTo-Json -Depth 5 -Compress
$file = New-TemporaryFile; Set-Content $file $body
az rest --method put --url "$base/resourceGroups/$rg/providers/Microsoft.Fabric/capacities/${capacity}?api-version=2023-11-01" `
    --body "@$file" -o none
Remove-Item $file
```

**Check:** `az rest --url "$base/resourceGroups/$rg/providers/Microsoft.Fabric/capacities/${capacity}?api-version=2023-11-01" --query properties.state`
returns `Active`.

Automated by [New-FabricCapacity.ps1](../../scripts/New-FabricCapacity.ps1).

## Step 3: Fabric workspace

![Step 3](img/standalone-step03.svg)

**Creates:** a workspace assigned to the capacity. The Fabric API identifies the capacity by its Fabric ID, which differs
from the Azure resource ID.

```powershell
$capacityId = (Invoke-Fabric GET capacities).value | Where-Object displayName -eq $capacity | Select-Object -Expand id
$workspace = Invoke-Fabric POST workspaces @{ displayName = 'SQL Mirroring Lab'; capacityId = $capacityId }
$workspace.id
```

**Check:** `(Invoke-Fabric GET "workspaces/$($workspace.id)").capacityId` equals `$capacityId`.

Automated by [New-FabricWorkspace.ps1](../../scripts/New-FabricWorkspace.ps1).

## Step 4: Gateway subnet, NSG rules and VNet data gateway

![Step 4](img/standalone-step04.svg)

**Creates:**

- subnet `fabric-gateway` `10.0.1.0/28`, delegated to `Microsoft.PowerPlatform/vnetaccesslinks`, where Fabric injects
  the gateway containers;
- NSG rule `AllowSqlFromFabricGateway` (priority 300) that admits TCP 1433 from the gateway subnet, and
  `DenySqlFromOtherSources` (priority 310) that blocks TCP 1433 from any other source;
- the Fabric VNet data gateway with one member, which sleeps after 30 idle minutes.

```powershell
$vnet = "${vm}VNET"; $nsg = "${vm}NSG"; $gatewayCidr = '10.0.1.0/28'
az network vnet subnet create -g $rg --vnet-name $vnet -n fabric-gateway --address-prefixes $gatewayCidr `
    --delegations Microsoft.PowerPlatform/vnetaccesslinks `
    --service-endpoints Microsoft.AzureActiveDirectory Microsoft.Storage -o none
az network nsg rule create -g $rg --nsg-name $nsg -n AllowSqlFromFabricGateway --priority 300 `
    --direction Inbound --access Allow --protocol Tcp --source-address-prefixes $gatewayCidr `
    --destination-port-ranges 1433 -o none
az network nsg rule create -g $rg --nsg-name $nsg -n DenySqlFromOtherSources --priority 310 `
    --direction Inbound --access Deny --protocol Tcp --destination-port-ranges 1433 -o none

$gateway = Invoke-Fabric POST gateways @{
    type = 'VirtualNetwork'; displayName = 'fabric-sql-lab-gateway'; capacityId = $capacityId
    virtualNetworkAzureResource = @{ subscriptionId = $sub; resourceGroupName = $rg
                                     virtualNetworkName = $vnet; subnetName = 'fabric-gateway' }
    inactivityMinutesBeforeSleep = 30; numberOfMemberGateways = 1
}
$gateway.id
```

**Check:** `Invoke-Fabric GET "gateways/$($gateway.id)"` returns the gateway with `numberOfMemberGateways = 1`.

Automated by [New-FabricGateway.ps1](../../scripts/New-FabricGateway.ps1).

## Step 5: SQL Server configuration and source database

![Step 5](img/standalone-step05.svg)

**Creates, inside the VM:**

- mixed-mode authentication and a static TCP port 1433 on all addresses (the SQL Server service restarts);
- the Windows Firewall rule `SqlFromFabricGateway` for TCP 1433 from the gateway subnet;
- SQL Server Agent with automatic start, required by the CDC capture job;
- database `FabricMirrorLab` with `dbo.Orders`, CDC with net changes and the reader role `OrdersCdcReaders`
  ([setup.sql](../../sql/setup.sql));
- the SQL login `fabric_lab_reader` with `CONNECT`, `SELECT` and membership of the CDC reader role.

The network settings run as SYSTEM:

```powershell
az vm run-command invoke -g $rg -n $vm --command-id RunPowerShellScript `
    --scripts '@scripts/Initialize-SourceNetwork.ps1' --parameters "GatewayCidr=$gatewayCidr" `
    --query 'value[].message' -o tsv
```

The database steps need a sysadmin login. On the SQL Server Marketplace image the VM administrator is sysadmin, while
SYSTEM is not, so this script runs as `labadmin` through a managed Run Command:

```powershell
$script = $GuestPrelude + @"
Set-Service SQLSERVERAGENT -StartupType Automatic; Start-Service SQLSERVERAGENT
Invoke-Sql 'localhost' ($(Get-FileText sql/setup.sql))
Invoke-Sql 'localhost' -Database FabricMirrorLab @'
IF SUSER_ID(N'fabric_lab_reader') IS NULL
    CREATE LOGIN fabric_lab_reader WITH PASSWORD = N'$mirrorPassword', CHECK_POLICY = ON;
IF USER_ID(N'fabric_lab_reader') IS NULL CREATE USER fabric_lab_reader FOR LOGIN fabric_lab_reader;
GRANT CONNECT, SELECT TO fabric_lab_reader;
ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_lab_reader;
SELECT name, is_cdc_enabled FROM sys.databases WHERE name = DB_NAME();
'@
"@
$file = New-TemporaryFile; Set-Content $file $script
az vm run-command create -g $rg --vm-name $vm -n SourceSetup --script "@$file" `
    --run-as-user labadmin --run-as-password $adminPassword --timeout-in-seconds 1200 -o none
Remove-Item $file
az vm run-command show -g $rg --vm-name $vm -n SourceSetup --instance-view `
    --query 'instanceView.{state:executionState, output:output, error:error}'
az vm run-command delete -g $rg --vm-name $vm -n SourceSetup --yes
```

**Check:** the output lists `FabricMirrorLab` with `is_cdc_enabled = 1`.

Automated by [Invoke-LabTest.ps1](../../scripts/Invoke-LabTest.ps1) with `-Initialize`, which runs
[Initialize-SourceNetwork.ps1](../../scripts/Initialize-SourceNetwork.ps1) and
[Test-Replication.ps1](../../scripts/Test-Replication.ps1).

## Step 6: Gateway connection and mirrored database

![Step 6](img/standalone-step06.svg)

**Creates:**

- a Fabric connection of type SQL that reaches the VM private IP through the VNet data gateway, with the
  `fabric_lab_reader` credentials;
- the mirrored database `MirroredOrders` for `dbo.Orders`, with its SQL analytics endpoint, and starts mirroring.

The Marketplace image presents a self-signed certificate that the gateway does not trust, so this isolated lab uses
`NotEncrypted`. With a certificate from a trusted CA, use `Encrypted`.

```powershell
$sourceIp = az vm show -g $rg -n $vm -d --query privateIps -o tsv
$connection = Invoke-Fabric POST connections @{
    connectivityType = 'VirtualNetworkGateway'; gatewayId = $gateway.id
    displayName = "SQL lab source ($sourceIp)"; privacyLevel = 'Organizational'
    connectionDetails = @{ type = 'SQL'; creationMethod = 'SQL'; parameters = @(
        @{ dataType = 'Text'; name = 'server'; value = $sourceIp }
        @{ dataType = 'Text'; name = 'database'; value = 'FabricMirrorLab' }) }
    credentialDetails = @{ connectionEncryption = 'NotEncrypted'; skipTestConnection = $false
        singleSignOnType = 'None'
        credentials = @{ credentialType = 'Basic'; username = 'fabric_lab_reader'; password = $mirrorPassword } }
}

$mirroring = @{ properties = @{
    source = @{ type = 'MSSQL'; typeProperties = @{ connection = $connection.id; database = 'FabricMirrorLab' } }
    target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
    mountedTables = @(@{ source = @{ typeProperties = @{ schemaName = 'dbo'; tableName = 'Orders' } } })
} }
$mirror = Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases" @{
    displayName = 'MirroredOrders'; definition = @{ parts = @(ConvertTo-InlinePart 'mirroring.json' $mirroring) } }
Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases/$($mirror.id)/startMirroring" | Out-Null
```

**Check:** after the initial snapshot,
`Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases/$($mirror.id)/getMirroringStatus"` returns
`Running`, and `getTablesMirroringStatus` on the same path reports `dbo.Orders` as `Replicating`.

Automated by [New-FabricMirror.ps1](../../scripts/New-FabricMirror.ps1) with `-AllowUnencryptedSql`.
