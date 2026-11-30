# Manual setup: SQL Server failover cluster instance

This guide builds the main lab: a two-node SQL Server 2022 failover cluster instance (FCI) on an Azure shared disk, a
domain controller, an internal load balancer that carries the FCI address, and native Fabric mirroring through a VNet
data gateway. An optional last step adds the Open Mirroring publisher. Read [the conventions and helpers](README.md)
first and define the helper functions in the session.

```powershell
$p = 'fmfci'; $loc = 'swedencentral'; $rg = "$p-fci-rg"
$dc = "$p-dc"; $n1 = "$p-s1"; $n2 = "$p-s2"; $domain = "$p.test"; $nb = $p.ToUpperInvariant()
$admin = 'fcilabadmin'; $adminPassword = '<password>'        # local admin, then domain admin
$svc = 'fcisqlsvc'; $svcPassword = '<password>'              # SQL Server and Agent service account
$mirrorPassword = '<password>'                               # SQL login of the Fabric connection
```

Address plan of VNet `10.77.0.0/24`:

| Address | Use |
|---|---|
| `10.77.0.0/26` | subnet `cluster` |
| `10.77.0.4` | domain controller `$p-dc` |
| `10.77.0.5`, `10.77.0.6` | cluster nodes `$p-s1`, `$p-s2` |
| `10.77.0.10` | WSFC cluster name `$p-wsfc` |
| `10.77.0.11` | FCI network name `$p-sql`, load balancer frontend |
| `10.77.0.20` | temporary media VM (step 8) |
| `10.77.0.64/28` | subnet `fabric-gateway` (step 12) |

## Step 1: RG, VNet and NAT gateway

![Step 1](img/fci-step01.svg)

**Creates:** the resource group, the VNet with subnet `cluster`, and a NAT gateway with a static public IP for
outbound traffic. Default outbound access is off, so the NAT gateway is the only path to the internet (Windows Update,
ODBC driver download, Fabric endpoints).

```powershell
az group create -n $rg -l $loc --tags purpose=fabric-fci-lab -o none
az network vnet create -g $rg -n "$p-vnet" --address-prefixes 10.77.0.0/24 `
    --subnet-name cluster --subnet-prefixes 10.77.0.0/26 -o none
az network public-ip create -g $rg -n "$p-egress-ip" --sku Standard -o none
az network nat gateway create -g $rg -n "$p-egress" --public-ip-addresses "$p-egress-ip" -o none
az network vnet subnet update -g $rg --vnet-name "$p-vnet" -n cluster `
    --default-outbound-access false --nat-gateway "$p-egress" -o none
```

When a policy blocks public IP addresses, skip the two NAT commands and use
`az network vnet subnet update ... --default-outbound-access true` instead.

**Check:** `az network vnet subnet show -g $rg --vnet-name "$p-vnet" -n cluster --query natGateway.id` returns the NAT
gateway ID.

## Step 2: Internal load balancer

![Step 2](img/fci-step02.svg)

**Creates:** a Standard internal load balancer whose frontend `sql` holds the FCI address `10.77.0.11`, the backend
pool `sqlnodes`, the health probe `primary` on TCP 59999, and rule `sql` for TCP 1433.

In Azure a cluster IP resource cannot answer ARP on the subnet, so the load balancer delivers the FCI address to the
node that owns the role. Only that node answers the probe (step 10). Floating IP keeps the destination address
`10.77.0.11`, which SQL Server listens on.

```powershell
az network lb create -g $rg -n "$p-ilb" --sku Standard --vnet-name "$p-vnet" --subnet cluster `
    --private-ip-address 10.77.0.11 --frontend-ip-name sql --backend-pool-name sqlnodes -o none
az network lb probe create -g $rg --lb-name "$p-ilb" -n primary --protocol Tcp --port 59999 -o none
az network lb rule create -g $rg --lb-name "$p-ilb" -n sql --protocol Tcp --frontend-port 1433 --backend-port 1433 `
    --frontend-ip-name sql --backend-pool-name sqlnodes --probe-name primary `
    --enable-floating-ip true --disable-outbound-snat true -o none
```

**Check:** `az network lb show -g $rg -n "$p-ilb" --query 'frontendIPConfigurations[0].privateIPAddress'` returns
`10.77.0.11`.

## Step 3: Availability set, NICs and VMs

![Step 3](img/fci-step03.svg)

**Creates:** availability set `$p-as` for the two nodes; three NICs with static addresses, the node NICs in the
backend pool; three Windows Server 2022 VMs without public IP addresses.

```powershell
az vm availability-set create -g $rg -n "$p-as" -o none
$hosts = @{ $dc = '10.77.0.4'; $n1 = '10.77.0.5'; $n2 = '10.77.0.6' }
foreach ($name in $dc, $n1, $n2) {
    az network nic create -g $rg -n "$name-nic" --vnet-name "$p-vnet" --subnet cluster `
        --private-ip-address $hosts[$name] -o none
    $extra = @()
    if ($name -ne $dc) {
        az network nic ip-config address-pool add -g $rg --nic-name "$name-nic" -n ipconfig1 `
            --lb-name "$p-ilb" --address-pool sqlnodes -o none
        $extra = @('--availability-set', "$p-as")
    }
    az vm create -g $rg -n $name --size Standard_D2s_v5 `
        --image MicrosoftWindowsServer:WindowsServer:2022-datacenter-g2:latest --nics "$name-nic" @extra `
        --storage-sku StandardSSD_LRS --security-type TrustedLaunch `
        --admin-username $admin --admin-password $adminPassword --no-wait -o none
}
foreach ($name in $dc, $n1, $n2) { az vm wait -g $rg -n $name --created }
```

**Check:** `az vm list -g $rg -d --query '[].{name:name, ip:privateIps, state:powerState}' -o table` lists three
running VMs with the planned addresses.

## Step 4: Shared disk and VNet DNS

![Step 4](img/fci-step04.svg)

**Creates:** a 256 GB Premium SSD (P15) with `maxShares = 2`, attached to both nodes on LUN 1 without host caching,
which SCSI persistent reservations require; the VNet DNS setting that points every VM to the domain controller.

```powershell
az disk create -g $rg -n "$p-sql-shared" --sku Premium_LRS --size-gb 256 --max-shares 2 -o none
foreach ($node in $n1, $n2) {
    az vm disk attach -g $rg --vm-name $node -n "$p-sql-shared" --lun 1 --caching None -o none
}
az network vnet update -g $rg -n "$p-vnet" --dns-servers 10.77.0.4 -o none
```

The VMs pick up the DNS setting at the next restart, which happens in steps 5 and 6.

**Check:** `az disk show -g $rg -n "$p-sql-shared" --query '{shares:maxShares, owners:managedByExtended}'` lists both
nodes.

Steps 1 to 4 are automated by [New-FciInfrastructure.ps1](../../labs/fci/New-FciInfrastructure.ps1).

## Step 5: Active Directory domain and accounts

![Step 5](img/fci-step05.svg)

**Creates:** the forest `$p.test` (NetBIOS name `FMFCI`) with DNS on `$p-dc`; the domain user `fcilabadmin` in Domain
Admins; the service account `fcisqlsvc`.

Promotion converts the local accounts of the DC into domain accounts, so the VM administrator becomes the domain
user `FMFCI\fcilabadmin`. The built-in Administrator gets a password first, because promotion requires one.

```powershell
Invoke-Guest $rg $dc @"
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools | Out-Null
`$safe = ConvertTo-SecureString '$adminPassword' -AsPlainText -Force
Get-LocalUser | Where-Object { `$_.SID.Value -like '*-500' } | Set-LocalUser -Password `$safe
Install-ADDSForest -DomainName $domain -DomainNetbiosName $nb -SafeModeAdministratorPassword `$safe ``
    -InstallDns -NoRebootOnCompletion -Force | Out-Null
"@
az vm restart -g $rg -n $dc -o none

Invoke-Guest $rg $dc @"
if (!(Get-ADUser -Filter "SamAccountName -eq '$admin'")) {
    New-ADUser -Name $admin -SamAccountName $admin -Enabled `$true ``
        -AccountPassword (ConvertTo-SecureString '$adminPassword' -AsPlainText -Force)
}
Add-ADGroupMember -Identity 'Domain Admins' -Members $admin
New-ADUser -Name $svc -SamAccountName $svc -Enabled `$true ``
    -AccountPassword (ConvertTo-SecureString '$svcPassword' -AsPlainText -Force)
Get-ADGroupMember 'Domain Admins' | Select-Object -Expand SamAccountName
"@
```

The forest can take a few minutes after the restart before AD cmdlets answer; repeat the second command if it fails.

**Check:** the output lists `fcilabadmin` among the Domain Admins.

## Step 6: Join the nodes to the domain

![Step 6](img/fci-step06.svg)

**Creates, on each node:** the Failover Clustering feature; Windows Firewall rules `FciLabSql` (TCP 1433 from the
cluster and gateway subnets) and `FciLabProbe` (TCP 59999 from the Azure probe address `168.63.129.16`); DNS pointing
to the DC; the domain membership.

```powershell
foreach ($node in $n1, $n2) {
    Invoke-Guest $rg $node @"
Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
New-NetFirewallRule -Name FciLabSql -DisplayName 'FCI lab SQL' -Direction Inbound -Protocol TCP ``
    -LocalPort 1433 -RemoteAddress 10.77.0.0/26, 10.77.0.64/28 -Action Allow | Out-Null
New-NetFirewallRule -Name FciLabProbe -DisplayName 'FCI lab load balancer probe' -Direction Inbound ``
    -Protocol TCP -LocalPort 59999 -RemoteAddress 168.63.129.16 -Action Allow | Out-Null
`$adapter = Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1
Set-DnsClientServerAddress -InterfaceIndex `$adapter.InterfaceIndex -ServerAddresses 10.77.0.4
`$cred = [pscredential]::new('$nb\$admin', (ConvertTo-SecureString '$adminPassword' -AsPlainText -Force))
Add-Computer -DomainName $domain -Credential `$cred
"@
    az vm restart -g $rg -n $node -o none
}
```

**Check:** `Invoke-Guest $rg $n1 '(Get-CimInstance Win32_ComputerSystem).Domain'` returns `fmfci.test`.

## Step 7: Failover cluster, cluster disk and witness

![Step 7](img/fci-step07.svg)

**Creates:** the Windows Server failover cluster `$p-wsfc` with static address `10.77.0.10`; the shared disk as
GPT volume `S:` labelled `SqlShared`, added to the cluster; the witness folder `C:\FciLab\Witness` and SMB share
`FciWitness` on the DC, with Modify rights for the cluster computer account and a firewall rule for TCP 445.

`New-Cluster` needs an unfiltered administrator token, so it runs through `Invoke-GuestAsDomainAdmin`.

```powershell
Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword @"
New-Cluster -Name $p-wsfc -Node $n1, $n2 -StaticAddress 10.77.0.10 -NoStorage | Out-Null
`$disk = Get-Disk | Where-Object { `$_.Size -eq 256GB -and !`$_.IsBoot -and !`$_.IsSystem }
`$disk | Set-Disk -IsOffline `$false; `$disk | Set-Disk -IsReadOnly `$false
`$disk | Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -UseMaximumSize -DriveLetter S |
    Format-Volume -FileSystem NTFS -NewFileSystemLabel SqlShared -Confirm:`$false | Out-Null
Get-ClusterAvailableDisk | Where-Object Number -eq `$disk.Number | Add-ClusterDisk
Get-ClusterNode | Format-Table Name, State
"@

Invoke-Guest $rg $dc @"
`$account = '$nb\$p-wsfc$'
New-Item C:\FciLab\Witness -ItemType Directory -Force | Out-Null
`$acl = Get-Acl C:\FciLab\Witness
`$acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    `$account, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
Set-Acl C:\FciLab\Witness `$acl
New-SmbShare -Name FciWitness -Path C:\FciLab\Witness -ChangeAccess `$account | Out-Null
New-NetFirewallRule -Name FciLabWitness -DisplayName 'FCI lab file share witness' -Direction Inbound ``
    -Protocol TCP -LocalPort 445 -RemoteAddress 10.77.0.0/26 -Action Allow | Out-Null
"@
```

The quorum switches to the file share witness in step 9, together with the cluster validation that SQL Server Setup
requires.

**Check:** the first command lists both nodes as `Up`.

## Step 8: SQL Server installation media

![Step 8](img/fci-step08.svg)

**Creates:** a temporary VM `$p-media` from the SQL Server 2022 Developer Marketplace image, which carries the full
setup folder `C:\SQLServerFull`; a read-only share `FciSqlMedia`; a copy of the media in `C:\FciLab\SqlMedia` on each
node. The VM is deleted at the end of the step.

The Marketplace image is the only unattended source of SQL Server Developer media that needs no download account. The
copy is checked against the Authenticode signature of `setup.exe`.

```powershell
az network nic create -g $rg -n "$p-media-nic" --vnet-name "$p-vnet" --subnet cluster `
    --private-ip-address 10.77.0.20 -o none
az vm create -g $rg -n "$p-media" --size Standard_D2s_v5 `
    --image MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest --nics "$p-media-nic" `
    --storage-sku StandardSSD_LRS --security-type TrustedLaunch `
    --admin-username $admin --admin-password $adminPassword -o none

Invoke-Guest $rg "$p-media" @"
New-SmbShare -Name FciSqlMedia -Path C:\SQLServerFull -ReadAccess "`$env:COMPUTERNAME\$admin" | Out-Null
New-NetFirewallRule -Name FciLabMedia -DisplayName 'FCI lab SQL media share' -Direction Inbound ``
    -Protocol TCP -LocalPort 445 -RemoteAddress 10.77.0.0/26 -Action Allow | Out-Null
"@

foreach ($node in $n1, $n2) {
    Invoke-Guest $rg $node @"
net use \\10.77.0.20\FciSqlMedia /user:$p-media\$admin '$adminPassword' | Out-Null
robocopy \\10.77.0.20\FciSqlMedia C:\FciLab\SqlMedia /MIR /R:2 /W:5 /NP /NFL /NDL | Out-Null
net use \\10.77.0.20\FciSqlMedia /delete /y | Out-Null
(Get-AuthenticodeSignature C:\FciLab\SqlMedia\setup.exe).Status
"@
}

az vm delete -g $rg -n "$p-media" --yes -o none
az network nic delete -g $rg -n "$p-media-nic" -o none
az disk delete --ids (az disk list -g $rg --query "[?starts_with(name, '$p-media')].id" -o tsv) --yes -o none
```

**Check:** each node returns `Valid`.

Automated by [New-FciSqlMedia.ps1](../../labs/fci/New-FciSqlMedia.ps1).

## Step 9: SQL Server FCI

![Step 9](img/fci-step09.svg)

**Creates:** the cluster validation report; the file share witness; the clustered SQL Server 2022 default instance in
role `SQL Server (MSSQLSERVER)` with network name `$p-sql`, address `10.77.0.11` and data on `S:\SqlData`, first on
node 1 and then extended to node 2. SQL Server and SQL Server Agent run as `FMFCI\fcisqlsvc`; `FMFCI\fcilabadmin` is
sysadmin; mixed-mode authentication is on for the Fabric SQL login.

SQL Server Setup refuses to install without a recent `Test-Cluster` report, and it must run on the node that owns
the disk.

```powershell
Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword @"
Test-Cluster -Node $n1, $n2 -WarningAction SilentlyContinue | Out-Null
Set-ClusterQuorum -FileShareWitness \\$dc\FciWitness | Out-Null
`$disk = Get-ClusterResource | Where-Object ResourceType -eq 'Physical Disk'
Move-ClusterGroup -Name `$disk.OwnerGroup -Node `$env:COMPUTERNAME -Wait 60 | Out-Null
`$network = (Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0').Name
`$arguments = @('/Q', '/IACCEPTSQLSERVERLICENSETERMS', '/UpdateEnabled=False', '/INSTANCENAME=MSSQLSERVER',
    '/ACTION=InstallFailoverCluster', '/FEATURES=SQLENGINE', '/FAILOVERCLUSTERNETWORKNAME=$p-sql',
    '/FAILOVERCLUSTERGROUP="SQL Server (MSSQLSERVER)"', "/FAILOVERCLUSTERDISKS=```"`$(`$disk.Name)```"",
    "/FAILOVERCLUSTERIPADDRESSES=```"IPv4;10.77.0.11;`$network;255.255.255.192```"",
    '/INSTALLSQLDATADIR=S:\SqlData', '/SQLSYSADMINACCOUNTS=$nb\$admin',
    '/SECURITYMODE=SQL', '/SAPWD=$svcPassword', '/SQLSVCACCOUNT=$nb\$svc', '/AGTSVCACCOUNT=$nb\$svc',
    '/SQLSVCPASSWORD=$svcPassword', '/AGTSVCPASSWORD=$svcPassword')
(Start-Process C:\FciLab\SqlMedia\setup.exe -ArgumentList `$arguments -Wait -PassThru).ExitCode
"@

Invoke-GuestAsDomainAdmin $rg $n2 "$nb\$admin" $adminPassword @"
`$arguments = @('/Q', '/IACCEPTSQLSERVERLICENSETERMS', '/UpdateEnabled=False', '/INSTANCENAME=MSSQLSERVER',
    '/ACTION=AddNode', '/SQLSVCPASSWORD=$svcPassword', '/AGTSVCPASSWORD=$svcPassword')
(Start-Process C:\FciLab\SqlMedia\setup.exe -ArgumentList `$arguments -Wait -PassThru).ExitCode
"@
```

Exit code `0` (or `3010`, restart required) means success. On failure, the details are in
`C:\Program Files\Microsoft SQL Server\160\Setup Bootstrap\Log\Summary.txt` on the node.

**Check:** `Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword 'Get-ClusterGroup | Format-Table Name, OwnerNode, State'`
shows `SQL Server (MSSQLSERVER)` online, and `Get-ClusterOwnerNode -Group 'SQL Server (MSSQLSERVER)'` lists both nodes.

## Step 10: Load balancer probe on the FCI IP

![Step 10](img/fci-step10.svg)

**Sets:** on the FCI IP resource, the probe port 59999 and a host mask `255.255.255.255`. The node that owns the role
answers the load balancer probe, so the frontend `10.77.0.11` follows the FCI after a failover. The host mask keeps
the address from conflicting with the subnet.

```powershell
Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword @"
`$group = Get-ClusterGroup -Name 'SQL Server (MSSQLSERVER)'
`$ip = `$group | Get-ClusterResource | Where-Object ResourceType -eq 'IP Address'
`$network = (Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0').Name
Stop-ClusterGroup -InputObject `$group -Wait 60 | Out-Null
`$ip | Set-ClusterParameter -Multiple @{ Address = '10.77.0.11'; ProbePort = 59999
    SubnetMask = '255.255.255.255'; Network = `$network; EnableDhcp = 0 }
Start-ClusterGroup -InputObject `$group -Wait 60 | Format-Table Name, OwnerNode, State
"@
```

**Check:** `Invoke-Guest $rg $dc 'Test-NetConnection 10.77.0.11 -Port 1433 | Select TcpTestSucceeded'` returns `True`.

Steps 5 to 10 are automated by [Invoke-FciGuest.ps1](../../labs/fci/Invoke-FciGuest.ps1), which runs the phases of
[Configure-FciGuest.ps1](../../labs/fci/Configure-FciGuest.ps1).

## Step 11: Source database, CDC and mirroring login

![Step 11](img/fci-step11.svg)

**Creates:** database `FciMirrorLab` with `dbo.Orders`, `dbo.AppliedOperations` and `dbo.LoadEvents`; CDC on the
mirrored tables with the reader role `OrdersCdcReaders` and a capture polling interval of 1 second; the idempotent
procedure `dbo.ApplyOrderChange`; `sa` disabled ([source.sql](../../labs/fci/source.sql)); the SQL login
`fabric_fci_reader` with `CONNECT`, `SELECT` and membership of the CDC reader role.

The script connects through the FCI network name, so it works on whichever node owns the role.

```powershell
Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword @"
`$server = 'tcp:$p-sql.$domain,1433'
Invoke-Sql `$server ($(Get-FileText labs/fci/source.sql))
Invoke-Sql `$server -Database FciMirrorLab @'
CREATE LOGIN fabric_fci_reader WITH PASSWORD = N'$mirrorPassword', CHECK_POLICY = ON;
CREATE USER fabric_fci_reader FOR LOGIN fabric_fci_reader;
GRANT CONNECT, SELECT TO fabric_fci_reader;
ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_fci_reader;
SELECT SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS node, SERVERPROPERTY('IsClustered') AS clustered,
       (SELECT is_cdc_enabled FROM sys.databases WHERE name = DB_NAME()) AS cdc;
'@
"@
```

**Check:** the output shows the owning node, `clustered = 1` and `cdc = 1`.

## Step 12: Workspace, gateway subnet and VNet data gateway

![Step 12](img/fci-step12.svg)

**Creates:** workspace `$p FCI Lab` on an existing F2 capacity (see step 2 of the [standalone guide](standalone.md));
subnet `fabric-gateway` `10.77.0.64/28` delegated to `Microsoft.PowerPlatform/vnetaccesslinks`; the VNet data gateway
`$p-fci-vnet-gateway` with one member.

```powershell
$capacityId = (Invoke-Fabric GET capacities).value | Where-Object displayName -eq '<capacity>' | Select-Object -Expand id
$workspace = Invoke-Fabric POST workspaces @{ displayName = "$p FCI Lab"; capacityId = $capacityId }

az network vnet subnet create -g $rg --vnet-name "$p-vnet" -n fabric-gateway --address-prefixes 10.77.0.64/28 `
    --delegations Microsoft.PowerPlatform/vnetaccesslinks -o none
$gateway = Invoke-Fabric POST gateways @{
    type = 'VirtualNetwork'; displayName = "$p-fci-vnet-gateway"; capacityId = $capacityId
    virtualNetworkAzureResource = @{ subscriptionId = $sub; resourceGroupName = $rg
                                     virtualNetworkName = "$p-vnet"; subnetName = 'fabric-gateway' }
    inactivityMinutesBeforeSleep = 30; numberOfMemberGateways = 1
}
```

**Check:** `Invoke-Fabric GET "gateways/$($gateway.id)"` returns the gateway.

## Step 13: Gateway connection and native mirror

![Step 13](img/fci-step13.svg)

**Creates:** a SQL connection to the FCI address `10.77.0.11` through the VNet data gateway with the
`fabric_fci_reader` credentials; the mirrored database `FciNativeMirror` for `dbo.Orders` and `dbo.LoadEvents`, and
starts mirroring.

The connection targets the address that the load balancer moves with the FCI, so a failover needs no change on the
Fabric side. The lab uses `NotEncrypted` because the instance presents a self-signed certificate; the
[nested guide](nested.md) shows the encrypted setup with a CA certificate.

```powershell
$connection = Invoke-Fabric POST connections @{
    connectivityType = 'VirtualNetworkGateway'; gatewayId = $gateway.id
    displayName = "$p FCI source (10.77.0.11)"; privacyLevel = 'Organizational'
    connectionDetails = @{ type = 'SQL'; creationMethod = 'SQL'; parameters = @(
        @{ dataType = 'Text'; name = 'server'; value = '10.77.0.11' }
        @{ dataType = 'Text'; name = 'database'; value = 'FciMirrorLab' }) }
    credentialDetails = @{ connectionEncryption = 'NotEncrypted'; skipTestConnection = $false
        singleSignOnType = 'None'
        credentials = @{ credentialType = 'Basic'; username = 'fabric_fci_reader'; password = $mirrorPassword } }
}
$mirroring = @{ properties = @{
    source = @{ type = 'MSSQL'; typeProperties = @{ connection = $connection.id; database = 'FciMirrorLab' } }
    target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
    mountedTables = @('Orders', 'LoadEvents' | ForEach-Object {
        @{ source = @{ typeProperties = @{ schemaName = 'dbo'; tableName = $_ } } } })
} }
$mirror = Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases" @{
    displayName = 'FciNativeMirror'; definition = @{ parts = @(ConvertTo-InlinePart 'mirroring.json' $mirroring) } }
Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases/$($mirror.id)/startMirroring" | Out-Null
```

**Check:** `getMirroringStatus` on the mirror returns `Running`, and `getTablesMirroringStatus` reports both tables
as `Replicating`.

Steps 12 and 13 are automated by [New-FciNativeMirror.ps1](../../labs/fci/New-FciNativeMirror.ps1) with
`-AllowUnencryptedSql`.

## Step 14: Open Mirroring publisher (optional)

![Step 14](img/fci-step14.svg)

**Creates:**

- the Open Mirroring item `FciPublisher` (source type `GenericMirror`), which exposes a OneLake landing zone;
- the system-assigned managed identity of `$p-dc`, with the Contributor role on the workspace so it can write to the
  landing zone;
- the Windows login of the DC computer account `FMFCI\FMFCI-DC$` with `db_datareader`, `OrdersCdcReaders`,
  `SELECT` on schema `cdc` and `VIEW DATABASE STATE`;
- on the DC: ODBC Driver 18 for SQL Server, the [Rust CDC publisher](../../labs/fci/publisher-rs/README.md) in
  `C:\CdcPublisher` with its configuration, and the scheduled task `CdcPublisher` that runs it as SYSTEM at startup.

The publisher runs as SYSTEM, so it authenticates to SQL Server as the DC computer account and to OneLake as the VM
managed identity; it stores no secret.

```powershell
$definition = @{ properties = @{
    source = @{ type = 'GenericMirror'; typeProperties = @{} }
    target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } } } }
$open = Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases" @{
    displayName = 'FciPublisher'; definition = @{ parts = @(ConvertTo-InlinePart 'mirroring.json' $definition) } }
Invoke-Fabric POST "workspaces/$($workspace.id)/mirroredDatabases/$($open.id)/startMirroring" | Out-Null

$principal = az vm identity assign -g $rg -n $dc --query systemAssignedIdentity -o tsv
Invoke-Fabric POST "workspaces/$($workspace.id)/roleAssignments" @{
    principal = @{ id = $principal; type = 'ServicePrincipal' }; role = 'Contributor' } | Out-Null

$dcLogin = "$nb\$($dc.ToUpperInvariant())$"
Invoke-GuestAsDomainAdmin $rg $n1 "$nb\$admin" $adminPassword @"
Invoke-Sql 'tcp:$p-sql.$domain,1433' -Database FciMirrorLab @'
CREATE LOGIN [$dcLogin] FROM WINDOWS;
CREATE USER [$dcLogin] FOR LOGIN [$dcLogin];
ALTER ROLE db_datareader ADD MEMBER [$dcLogin];
ALTER ROLE OrdersCdcReaders ADD MEMBER [$dcLogin];
GRANT SELECT ON SCHEMA::cdc TO [$dcLogin];
GRANT VIEW DATABASE STATE TO [$dcLogin];
'@
"@
```

The configuration starts from [publisher.toml.example](../../labs/fci/publisher-rs/publisher.toml.example) with the
FCI name and the landing zone of the new item:

```powershell
$landing = "https://onelake.dfs.fabric.microsoft.com/$($workspace.id)/$($open.id)/Files/LandingZone"
$toml = (Get-Content -Raw labs/fci/publisher-rs/publisher.toml.example) `
    -replace '(?m)^server = .*$', "server = `"$p-sql.$domain`"" `
    -replace '(?m)^landing_zone = .*$', "landing_zone = `"$landing`""
$tomlB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($toml))

Invoke-Guest $rg $dc @"
`$dir = 'C:\CdcPublisher'
New-Item "`$dir\logs" -ItemType Directory -Force | Out-Null
icacls `$dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' | Out-Null
Invoke-WebRequest 'https://go.microsoft.com/fwlink/?linkid=2378279' -OutFile "`$env:TEMP\msodbcsql18.msi" -UseBasicParsing
Start-Process msiexec.exe -Wait -ArgumentList "/i `$env:TEMP\msodbcsql18.msi /quiet /norestart IACCEPTMSODBCSQLLICENSETERMS=YES"
Invoke-WebRequest 'https://github.com/faustinopalma/SQL-server-to-Fabric/releases/download/publisher-latest/cdc-publisher.exe' ``
    -OutFile "`$dir\cdc-publisher.exe" -UseBasicParsing
[IO.File]::WriteAllText("`$dir\publisher.toml", [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$tomlB64')))
Set-Content "`$dir\run-publisher.cmd" -Encoding ASCII -Value @(
    '@echo off', 'cd /d C:\CdcPublisher', ':loop',
    'cdc-publisher.exe -c publisher.toml run >nul 2>>logs\stderr.log',
    'if errorlevel 3 (timeout /t 300 /nobreak >nul) else (timeout /t 10 /nobreak >nul)', 'goto loop')
`$action = New-ScheduledTaskAction -Execute cmd.exe -Argument "/c ```"`$dir\run-publisher.cmd```"" -WorkingDirectory `$dir
`$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
`$principal = New-ScheduledTaskPrincipal -UserId SYSTEM -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName CdcPublisher -Action `$action -Settings `$settings -Principal `$principal ``
    -Trigger (New-ScheduledTaskTrigger -AtStartup) -Force | Out-Null
& "`$dir\cdc-publisher.exe" -c "`$dir\publisher.toml" check 2>&1 | Out-String
Start-ScheduledTask -TaskName CdcPublisher
"@
```

The wrapper loop restarts the publisher after any exit. Exit code 3 means every table stopped on a fatal condition,
so the loop waits 5 minutes before the next attempt.

**Check:** `check` reports a successful SQL connection and landing zone access; after a minute,
`getTablesMirroringStatus` on `FciPublisher` lists the published tables.

Automated by [New-FciPublisher.ps1](../../labs/fci/New-FciPublisher.ps1).
