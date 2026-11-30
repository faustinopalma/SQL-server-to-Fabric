# Manual setup: Always On availability group

This guide adds a two-replica SQL Server 2022 availability group (AG) with a listener to the network and domain of the
[FCI lab](fci.md), and mirrors the AG database to Fabric through the same VNet data gateway. Read
[the conventions and helpers](README.md) first and define the helper functions in the session.

**Prerequisites from the FCI guide:** steps 1 (resource group, VNet, NAT gateway), 3 and 5 (domain controller and
domain accounts), and 12 (workspace, gateway subnet and VNet data gateway). The FCI nodes, shared disk and FCI itself
are independent of this lab.

```powershell
$p = 'fmfci'; $rg = "$p-fci-rg"; $dc = "$p-dc"; $domain = "$p.test"; $nb = $p.ToUpperInvariant()
$r1 = "$p-ag1"; $r2 = "$p-ag2"; $ag = 'AgLab'; $db = 'AgMirrorLab'
$listener = "$p-aglsn"; $agCluster = "$p-agwsfc"
$admin = 'fcilabadmin'; $adminPassword = '<password>'    # local admin of the replicas, and the domain admin
$mirrorPassword = '<password>'                           # SQL login of the Fabric connection
$mirrorSid = '0x' + [guid]::NewGuid().ToString('N').ToUpperInvariant()
$workspaceId = '<workspace-id>'; $gatewayId = '<gateway-id>'   # from FCI step 12
```

Addresses added to subnet `cluster` (`10.77.0.0/26`):

| Address | Use |
|---|---|
| `10.77.0.21`, `10.77.0.22` | replicas `$p-ag1`, `$p-ag2` |
| `10.77.0.23` | WSFC cluster name `$p-agwsfc` |
| `10.77.0.24` | listener `$p-aglsn`, load balancer frontend |

## Step 1: Load balancer for the listener

![Step 1](img/ag-step01.svg)

**Creates:** the Standard internal load balancer `$p-ag-ilb` with frontend `listener` on `10.77.0.24`, backend pool
`replicas`, health probe `primary` on TCP 59998, and rule `sql` for TCP 1433 with floating IP. The listener IP
resource answers the probe on the primary replica only (step 8), so the frontend always reaches the primary.

```powershell
az network lb create -g $rg -n "$p-ag-ilb" --sku Standard --vnet-name "$p-vnet" --subnet cluster `
    --private-ip-address 10.77.0.24 --frontend-ip-name listener --backend-pool-name replicas -o none
az network lb probe create -g $rg --lb-name "$p-ag-ilb" -n primary --protocol Tcp --port 59998 -o none
az network lb rule create -g $rg --lb-name "$p-ag-ilb" -n sql --protocol Tcp --frontend-port 1433 --backend-port 1433 `
    --frontend-ip-name listener --backend-pool-name replicas --probe-name primary `
    --enable-floating-ip true --disable-outbound-snat true -o none
```

**Check:** `az network lb show -g $rg -n "$p-ag-ilb" --query 'frontendIPConfigurations[0].privateIPAddress'` returns
`10.77.0.24`.

## Step 2: Availability set, NICs and SQL Server VMs

![Step 2](img/ag-step02.svg)

**Creates:** availability set `$p-ag-as`; two NICs with static addresses in the backend pool `replicas`; two VMs from
the SQL Server 2022 Developer Marketplace image. Each replica keeps its databases on its own disks, so no shared disk
is needed.

```powershell
az vm availability-set create -g $rg -n "$p-ag-as" -o none
$ips = @{ $r1 = '10.77.0.21'; $r2 = '10.77.0.22' }
foreach ($name in $r1, $r2) {
    az network nic create -g $rg -n "$name-nic" --vnet-name "$p-vnet" --subnet cluster `
        --private-ip-address $ips[$name] --lb-name "$p-ag-ilb" --lb-address-pools replicas -o none
    az vm create -g $rg -n $name --size Standard_D2s_v5 `
        --image MicrosoftSQLServer:sql2022-ws2022:sqldev-gen2:latest --nics "$name-nic" --availability-set "$p-ag-as" `
        --storage-sku StandardSSD_LRS --security-type TrustedLaunch `
        --admin-username $admin --admin-password $adminPassword --no-wait -o none
}
foreach ($name in $r1, $r2) { az vm wait -g $rg -n $name --created }
```

**Check:** `az vm list -g $rg -d --query "[?starts_with(name, '$p-ag')].{name:name, ip:privateIps}" -o table` lists
both replicas.

Steps 1 and 2 are automated by [New-AgInfrastructure.ps1](../../labs/ag/New-AgInfrastructure.ps1).

## Step 3: Join the replicas to the domain

![Step 3](img/ag-step03.svg)

**Creates, on each replica:** the Failover Clustering feature; Windows Firewall rules `AgLabSql` (TCP 1433 from the
cluster and gateway subnets), `AgLabEndpoint` (TCP 5022 from the cluster subnet) and `AgLabProbe` (TCP 59998 from
`168.63.129.16`); DNS pointing to the DC; the domain membership.

```powershell
foreach ($name in $r1, $r2) {
    Invoke-Guest $rg $name @"
Install-WindowsFeature Failover-Clustering -IncludeManagementTools | Out-Null
New-NetFirewallRule -Name AgLabSql -DisplayName 'AG lab SQL' -Direction Inbound -Protocol TCP -LocalPort 1433 ``
    -RemoteAddress 10.77.0.0/26, 10.77.0.64/28 -Action Allow | Out-Null
New-NetFirewallRule -Name AgLabEndpoint -DisplayName 'AG lab database mirroring endpoint' -Direction Inbound ``
    -Protocol TCP -LocalPort 5022 -RemoteAddress 10.77.0.0/26 -Action Allow | Out-Null
New-NetFirewallRule -Name AgLabProbe -DisplayName 'AG lab load balancer probe' -Direction Inbound ``
    -Protocol TCP -LocalPort 59998 -RemoteAddress 168.63.129.16 -Action Allow | Out-Null
`$adapter = Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1
Set-DnsClientServerAddress -InterfaceIndex `$adapter.InterfaceIndex -ServerAddresses 10.77.0.4
`$cred = [pscredential]::new('$nb\$admin', (ConvertTo-SecureString '$adminPassword' -AsPlainText -Force))
Add-Computer -DomainName $domain -Credential `$cred
"@
    az vm restart -g $rg -n $name -o none
}
```

**Check:** `Invoke-Guest $rg $r1 '(Get-CimInstance Win32_ComputerSystem).Domain'` returns `fmfci.test`.

## Step 4: Prepare SQL Server

![Step 4](img/ag-step04.svg)

**Sets, on each replica:**

- mixed-mode authentication, static TCP port 1433, SQL Server Agent with automatic start;
- `@@SERVERNAME` aligned with the computer name, because the image was generalized under another name and replica
  names must match;
- `FMFCI\fcilabadmin` as sysadmin;
- the `NT AUTHORITY\SYSTEM` login with `ALTER ANY AVAILABILITY GROUP`, `CONNECT SQL` and `VIEW SERVER STATE`, which
  the cluster resource DLL uses for health detection;
- the SQL login `fabric_ag_reader` with the same SID on both replicas, so the database user that the AG replicates
  maps to the local login after a failover.

Current Marketplace images do not make SYSTEM a sysadmin. The script therefore starts SQL Server once in single-user
mode restricted to the application name `AgLabBootstrap`, where local administrators, SYSTEM included, are sysadmin.

```powershell
foreach ($name in $r1, $r2) {
    Invoke-Guest $rg $name @"
`$root = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
`$engine = "`$root\`$((Get-ItemProperty "`$root\Instance Names\SQL").MSSQLSERVER)\MSSQLServer"
`$tcp = "`$engine\SuperSocketNetLib\Tcp"
Set-ItemProperty `$engine -Name LoginMode -Value 2
Set-ItemProperty `$tcp -Name Enabled -Value 1
Set-ItemProperty `$tcp -Name ListenOnAllIPs -Value 1
Set-ItemProperty "`$tcp\IPAll" -Name TcpPort -Value '1433'
Set-ItemProperty "`$tcp\IPAll" -Name TcpDynamicPorts -Value ''
Set-Service SQLSERVERAGENT -StartupType Automatic
Stop-Service SQLSERVERAGENT, MSSQLSERVER -Force
net start MSSQLSERVER /mAgLabBootstrap | Out-Null
try {
    Invoke-Sql . -App AgLabBootstrap @'
IF @@SERVERNAME <> CONVERT(sysname, SERVERPROPERTY('MachineName'))
BEGIN
    DECLARE @Old sysname = @@SERVERNAME, @New sysname = CONVERT(sysname, SERVERPROPERTY('MachineName'));
    EXEC sp_dropserver @server = @Old;
    EXEC sp_addserver @server = @New, @local = 'local';
END;
CREATE LOGIN [$nb\$admin] FROM WINDOWS;
ALTER SERVER ROLE sysadmin ADD MEMBER [$nb\$admin];
IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
GRANT ALTER ANY AVAILABILITY GROUP, CONNECT SQL, VIEW SERVER STATE TO [NT AUTHORITY\SYSTEM];
CREATE LOGIN fabric_ag_reader WITH PASSWORD = N'$mirrorPassword', SID = $mirrorSid, CHECK_POLICY = ON;
'@
} finally {
    net stop MSSQLSERVER /y | Out-Null
    Start-Service MSSQLSERVER, SQLSERVERAGENT
}
Invoke-Sql . "SELECT @@SERVERNAME AS server, SUSER_SID(N'fabric_ag_reader') AS mirror_sid"
"@
}
```

**Check:** each replica reports its own computer name and the same `mirror_sid`.

## Step 5: Failover cluster and file share witness

![Step 5](img/ag-step05.svg)

**Creates:** the cluster `$p-agwsfc` with static address `10.77.0.23` and no storage; the witness folder
`C:\FciLab\AgWitness` and share `AgWitness` on the DC, with Modify rights for the cluster computer account; the
file share witness quorum.

```powershell
Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword `
    "New-Cluster -Name $agCluster -Node $r1, $r2 -StaticAddress 10.77.0.23 -NoStorage | Out-Null; Get-ClusterNode"

Invoke-Guest $rg $dc @"
`$account = '$nb\$agCluster$'
New-Item C:\FciLab\AgWitness -ItemType Directory -Force | Out-Null
`$acl = Get-Acl C:\FciLab\AgWitness
`$acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
    `$account, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
Set-Acl C:\FciLab\AgWitness `$acl
New-SmbShare -Name AgWitness -Path C:\FciLab\AgWitness -ChangeAccess `$account | Out-Null
if (!(Get-NetFirewallRule -Name FciLabWitness -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name FciLabWitness -DisplayName 'Lab file share witness' -Direction Inbound ``
        -Protocol TCP -LocalPort 445 -RemoteAddress 10.77.0.0/26 -Action Allow | Out-Null
}
"@

Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword "Set-ClusterQuorum -FileShareWitness \\$dc\AgWitness"
```

**Check:** the quorum command reports `\\fmfci-dc\AgWitness` as witness resource.

## Step 6: Always On and the mirroring endpoint

![Step 6](img/ag-step06.svg)

**Sets, on each replica:** the Always On feature (through the SQL Server WMI provider, followed by a service restart);
the database mirroring endpoint `Hadr_endpoint` on TCP 5022 with Windows authentication and AES encryption; `CONNECT`
on the endpoint for the partner computer account, because the Marketplace instance runs as `NT Service\MSSQLSERVER`
and authenticates to the partner as the computer; the `AlwaysOn_health` event session at startup.

```powershell
foreach ($pair in @(@($r1, $r2), @($r2, $r1))) {
    $partner = "$nb\$($pair[1])$"
    Invoke-GuestAsDomainAdmin $rg $pair[0] "$nb\$admin" $adminPassword @"
`$setting = Get-CimInstance -Namespace root\Microsoft\SqlServer\ComputerManagement16 -ClassName HADRServiceSettings |
    Where-Object InstanceName -eq 'MSSQLSERVER'
Invoke-CimMethod -InputObject `$setting -MethodName ChangeHADRService -Arguments @{ HADRServiceEnabled = [uint32]1 } | Out-Null
Restart-Service MSSQLSERVER -Force; Start-Service SQLSERVERAGENT
Invoke-Sql . @'
CREATE ENDPOINT [Hadr_endpoint] STATE = STARTED AS TCP (LISTENER_PORT = 5022)
    FOR DATABASE_MIRRORING (ROLE = ALL, AUTHENTICATION = WINDOWS NEGOTIATE, ENCRYPTION = REQUIRED ALGORITHM AES);
CREATE LOGIN [$partner] FROM WINDOWS;
GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO [$partner];
ALTER EVENT SESSION [AlwaysOn_health] ON SERVER WITH (STARTUP_STATE = ON);
ALTER EVENT SESSION [AlwaysOn_health] ON SERVER STATE = START;
SELECT SERVERPROPERTY('IsHadrEnabled') AS hadr, name, state_desc, port
FROM sys.tcp_endpoints WHERE type_desc = 'DATABASE_MIRRORING';
'@
"@
}
```

**Check:** each replica returns `hadr = 1` and `Hadr_endpoint` `STARTED` on port 5022.

## Step 7: Database and availability group

![Step 7](img/ag-step07.svg)

**Creates:** database `AgMirrorLab` on the first replica from the FCI [source.sql](../../labs/fci/source.sql) with the
database name replaced (tables, CDC, reader role, procedures); the user `fabric_ag_reader` with `CONNECT`, `SELECT`
and the CDC reader role; full recovery and a full backup that starts the log chain; the availability group `AgLab`
with synchronous commit, automatic failover, automatic seeding and non-readable secondaries; the join of the second
replica.

The backup goes to `NUL`: automatic seeding only needs the log chain to exist.

```powershell
$source = (Get-Content -Raw labs/fci/source.sql).Replace('FciMirrorLab', $db)
$sourceB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($source))
$replicas = ($r1, $r2 | ForEach-Object {
    "N'$_' WITH (ENDPOINT_URL = N'TCP://$_.${domain}:5022', AVAILABILITY_MODE = SYNCHRONOUS_COMMIT, " +
    "FAILOVER_MODE = AUTOMATIC, SEEDING_MODE = AUTOMATIC, SECONDARY_ROLE (ALLOW_CONNECTIONS = NO))" }) -join ', '

Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword @"
Invoke-Sql . ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$sourceB64')))
Invoke-Sql . -Database $db @'
CREATE USER fabric_ag_reader FOR LOGIN fabric_ag_reader;
GRANT CONNECT, SELECT TO fabric_ag_reader;
ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_ag_reader;
ALTER DATABASE [$db] SET RECOVERY FULL;
BACKUP DATABASE [$db] TO DISK = N'NUL';
CREATE AVAILABILITY GROUP [$ag] WITH (AUTOMATED_BACKUP_PREFERENCE = PRIMARY, DB_FAILOVER = ON)
    FOR DATABASE [$db] REPLICA ON $replicas;
'@
"@

Invoke-GuestAsDomainAdmin $rg $r2 "$nb\$admin" $adminPassword @"
Invoke-Sql . "ALTER AVAILABILITY GROUP [$ag] JOIN; ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;"
do {
    Start-Sleep -Seconds 5
    `$state = Invoke-Sql . "SELECT synchronization_state_desc FROM sys.dm_hadr_database_replica_states WHERE is_local = 1"
} until ("`$state" -match 'SYNCHRONIZED')
`$state
"@
```

**Check:** the second command ends with `SYNCHRONIZED`.

## Step 8: Listener and probe

![Step 8](img/ag-step08.svg)

**Creates:** the listener `$p-aglsn` on `10.77.0.24`, port 1433. **Sets** on its IP resource the probe port 59998
and the host mask `255.255.255.255`, as for the FCI address.

```powershell
Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword @"
Invoke-Sql . "ALTER AVAILABILITY GROUP [$ag] ADD LISTENER N'$listener' (WITH IP ((N'10.77.0.24', N'255.255.255.192')), PORT = 1433);"
`$ip = Get-ClusterResource | Where-Object { `$_.ResourceType -eq 'IP Address' -and `$_.OwnerGroup.Name -eq '$ag' }
`$network = (Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0').Name
`$ip | Set-ClusterParameter -Multiple @{ Address = '10.77.0.24'; ProbePort = 59998
    SubnetMask = '255.255.255.255'; Network = `$network; EnableDhcp = 0 }
Stop-ClusterResource -InputObject `$ip | Out-Null
Get-ClusterResource | Where-Object { `$_.OwnerGroup.Name -eq '$ag' } | Start-ClusterResource | Out-Null
Get-ClusterResource | Where-Object { `$_.OwnerGroup.Name -eq '$ag' } | Format-Table Name, ResourceType, State, OwnerNode
"@
```

**Check:** all resources of group `AgLab` are `Online`, and
`Invoke-Guest $rg $dc 'Test-NetConnection 10.77.0.24 -Port 1433 | Select TcpTestSucceeded'` returns `True`.

## Step 9: CDC jobs and role guard

![Step 9](img/ag-step09.svg)

**Creates, on each replica:** the CDC capture job (polling interval 1 second) and cleanup job; the SQL Server Agent
job `AgLab CDC role guard`, which every 10 seconds enables and starts the CDC jobs on the primary and disables and
stops them on a secondary.

The CDC jobs live in `msdb`, which the AG does not replicate, and `sp_cdc_add_job` needs a writable database. On the
first replica `source.sql` already created them when it enabled CDC; the AG then fails over so that the same script
creates them on the second replica. `msdb.dbo.cdc_jobs` exists only after the first `sp_cdc_add_job` on an instance,
hence the separate first batch.

```powershell
$guard = @"
DECLARE @Db sysname = N'$db';
DECLARE @Capture uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = N'cdc.' + @Db + N'_capture');
DECLARE @Cleanup uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = N'cdc.' + @Db + N'_cleanup');
IF @Capture IS NULL RETURN;
DECLARE @Primary tinyint = ISNULL(sys.fn_hadr_is_primary_replica(@Db), 0);
DECLARE @Running bit = CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity
    WHERE session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions) AND job_id = @Capture
      AND start_execution_date IS NOT NULL AND stop_execution_date IS NULL) THEN 1 ELSE 0 END;
IF (SELECT enabled FROM msdb.dbo.sysjobs WHERE job_id = @Capture) <> @Primary
    EXEC msdb.dbo.sp_update_job @job_id = @Capture, @enabled = @Primary;
IF @Cleanup IS NOT NULL AND (SELECT enabled FROM msdb.dbo.sysjobs WHERE job_id = @Cleanup) <> @Primary
    EXEC msdb.dbo.sp_update_job @job_id = @Cleanup, @enabled = @Primary;
IF @Primary = 1 AND @Running = 0 EXEC msdb.dbo.sp_start_job @job_id = @Capture;
IF @Primary = 0 AND @Running = 1 EXEC msdb.dbo.sp_stop_job @job_id = @Capture;
"@
$jobs = @"
Invoke-Sql . -Database $db @'
IF OBJECT_ID(N'msdb.dbo.cdc_jobs') IS NULL EXEC sys.sp_cdc_add_job @job_type = N'capture', @pollinginterval = 1;
GO
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'capture')
    EXEC sys.sp_cdc_add_job @job_type = N'capture', @pollinginterval = 1;
ELSE
    EXEC sys.sp_cdc_change_job @job_type = N'capture', @pollinginterval = 1;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'cleanup')
    EXEC sys.sp_cdc_add_job @job_type = N'cleanup';
'@
Invoke-Sql . @'
DECLARE @Owner sysname = SUSER_SNAME(0x01);
EXEC msdb.dbo.sp_add_job @job_name = N'$ag CDC role guard', @owner_login_name = @Owner;
EXEC msdb.dbo.sp_add_jobstep @job_name = N'$ag CDC role guard', @step_name = N'Align CDC jobs with the replica role',
    @subsystem = N'TSQL', @database_name = N'master', @command = N'$($guard.Replace("'", "''"))';
EXEC msdb.dbo.sp_add_jobschedule @job_name = N'$ag CDC role guard', @name = N'Every 10 seconds',
    @freq_type = 4, @freq_interval = 1, @freq_subday_type = 2, @freq_subday_interval = 10;
EXEC msdb.dbo.sp_add_jobserver @job_name = N'$ag CDC role guard';
'@
"@

Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword $jobs
Invoke-GuestAsDomainAdmin $rg $r2 "$nb\$admin" $adminPassword "Invoke-Sql . 'ALTER AVAILABILITY GROUP [$ag] FAILOVER;'"
Invoke-GuestAsDomainAdmin $rg $r2 "$nb\$admin" $adminPassword $jobs
Invoke-GuestAsDomainAdmin $rg $r1 "$nb\$admin" $adminPassword "Invoke-Sql . 'ALTER AVAILABILITY GROUP [$ag] FAILOVER;'"
```

**Check:** after 10 seconds, on each replica
`SELECT name, enabled FROM msdb.dbo.sysjobs WHERE name LIKE N'cdc.%'` shows the jobs enabled on the primary only.

Steps 3 to 9 are automated by [Invoke-AgGuest.ps1](../../labs/ag/Invoke-AgGuest.ps1), which runs the phases of
[Configure-AgGuest.ps1](../../labs/ag/Configure-AgGuest.ps1).

## Step 10: Gateway connection and native mirror

![Step 10](img/ag-step10.svg)

**Creates:** a SQL connection to the listener name `$p-aglsn.$p.test` through the FCI lab VNet data gateway, which
resolves the name through the VNet DNS server; the mirrored database `AgNativeMirror` for `dbo.Orders` and
`dbo.LoadEvents`, and starts mirroring.

```powershell
$server = "$listener.$domain"
$connection = Invoke-Fabric POST connections @{
    connectivityType = 'VirtualNetworkGateway'; gatewayId = $gatewayId
    displayName = "$p AG source ($server)"; privacyLevel = 'Organizational'
    connectionDetails = @{ type = 'SQL'; creationMethod = 'SQL'; parameters = @(
        @{ dataType = 'Text'; name = 'server'; value = $server }
        @{ dataType = 'Text'; name = 'database'; value = $db }) }
    credentialDetails = @{ connectionEncryption = 'NotEncrypted'; skipTestConnection = $false
        singleSignOnType = 'None'
        credentials = @{ credentialType = 'Basic'; username = 'fabric_ag_reader'; password = $mirrorPassword } }
}
$mirroring = @{ properties = @{
    source = @{ type = 'MSSQL'; typeProperties = @{ connection = $connection.id; database = $db } }
    target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
    mountedTables = @('Orders', 'LoadEvents' | ForEach-Object {
        @{ source = @{ typeProperties = @{ schemaName = 'dbo'; tableName = $_ } } } })
} }
$mirror = Invoke-Fabric POST "workspaces/$workspaceId/mirroredDatabases" @{
    displayName = 'AgNativeMirror'; definition = @{ parts = @(ConvertTo-InlinePart 'mirroring.json' $mirroring) } }
Invoke-Fabric POST "workspaces/$workspaceId/mirroredDatabases/$($mirror.id)/startMirroring" | Out-Null
```

**Check:** `getMirroringStatus` returns `Running` and `getTablesMirroringStatus` reports both tables as `Replicating`.

Automated by [New-FciNativeMirror.ps1](../../labs/fci/New-FciNativeMirror.ps1) with `-Lab ag -DisplayName AgNativeMirror`,
the listener FQDN as `-Server` and `-AllowUnencryptedSql`.
