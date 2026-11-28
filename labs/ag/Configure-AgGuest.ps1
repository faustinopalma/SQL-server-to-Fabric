param($Phase, $Config, $Admin, $AdminPassword, $PhaseSecret)

$ErrorActionPreference = 'Stop'
$netbios = $Config.domain.Split('.')[0].ToUpperInvariant()
$adminAccount = "$netbios\$Admin"
$db = $Config.database
$ag = $Config.agName
$listener = "tcp:$($Config.sqlName).$($Config.domain),1433"
$guardJob = "$ag CDC role guard"

function Invoke-Sql {
    param([string]$Server, [string]$Query, [hashtable]$Parameters = @{}, [string]$Database = 'master', [int]$Timeout = 120,
        [string]$AppName = 'AgLab')
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
        'Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=15;Pooling=False')
    # Windows PowerShell adapts the builder as a dictionary, so use the keyword indexer.
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = $Database
    $builder['Application Name'] = $AppName
    $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
    try {
        $connection.Open()
        $cmd = $connection.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $Timeout
        foreach ($key in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue("@$key", $Parameters[$key]) }
        $table = [Data.DataTable]::new()
        $reader = $cmd.ExecuteReader()
        try { if ($reader.FieldCount -gt 0) { $table.Load($reader) } } finally { $reader.Dispose() }
        , $table
    } finally { $connection.Dispose() }
}
function Format-Rows($Table) { $Table | Format-Table -AutoSize | Out-String -Width 220 }
function Get-Replicas {
    Invoke-Sql $listener @'
SELECT ar.replica_server_name AS Replica, rs.role_desc AS Role, rs.connected_state_desc AS Connected,
       ar.availability_mode_desc AS Mode, ar.failover_mode_desc AS Failover,
       drs.synchronization_state_desc AS DbState, drs.log_send_queue_size AS SendQueueKb, drs.redo_queue_size AS RedoQueueKb
FROM sys.availability_replicas AS ar
JOIN sys.availability_groups AS g ON g.group_id = ar.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.replica_id = ar.replica_id
LEFT JOIN sys.dm_hadr_database_replica_states AS drs ON drs.replica_id = ar.replica_id AND drs.database_id = DB_ID(@Db)
WHERE g.name = @Ag ORDER BY ar.replica_server_name
'@ @{ Db = $db; Ag = $ag }
}

switch ($Phase) {
    Witness {
        $clusterAccount = "$netbios\$($Config.cluster)`$"
        $folder = 'C:\FciLab\AgWitness'
        [void](New-Item $folder -ItemType Directory -Force)
        $acl = Get-Acl $folder
        $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $clusterAccount, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl $folder $acl
        if (!(Get-SmbShare -Name AgWitness -ErrorAction SilentlyContinue)) {
            $null = New-SmbShare -Name AgWitness -Path $folder -ChangeAccess $clusterAccount
        }
        if (!(Get-NetFirewallRule -Name FciLabWitness -ErrorAction SilentlyContinue)) {
            $null = New-NetFirewallRule -Name FciLabWitness -DisplayName 'Lab file share witness' `
                -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress $Config.clusterSubnet -Action Allow
        }
    }
    Join {
        $null = Install-WindowsFeature Failover-Clustering -IncludeManagementTools
        foreach ($rule in @(
            @{ Name = 'AgLabSql'; DisplayName = 'AG lab SQL'; LocalPort = 1433; RemoteAddress = @($Config.clusterSubnet, $Config.gatewaySubnet) }
            @{ Name = 'AgLabEndpoint'; DisplayName = 'AG lab database mirroring endpoint'; LocalPort = 5022; RemoteAddress = @($Config.clusterSubnet) }
            @{ Name = 'AgLabProbe'; DisplayName = 'AG lab load balancer probe'; LocalPort = $Config.probePort; RemoteAddress = @('168.63.129.16') }
        )) {
            if (!(Get-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue)) {
                $null = New-NetFirewallRule @rule -Direction Inbound -Protocol TCP -Action Allow
            }
        }
        if (!(Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
            $adapter = Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1
            Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ServerAddresses $Config.dcIp
            $auth = [pscredential]::new($adminAccount, (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
            Add-Computer -DomainName $Config.domain -Credential $auth
            'Joined; restart required.'
        }
    }
    Prepare {
        # Runs as SYSTEM. Current Marketplace images do not make SYSTEM sysadmin, so the first run bootstraps
        # through single-user mode, where members of the local Administrators group are sysadmin.
        $root = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
        $instance = (Get-ItemProperty "$root\Instance Names\SQL").MSSQLSERVER
        $engine = "$root\$instance\MSSQLServer"
        $tcp = "$engine\SuperSocketNetLib\Tcp"
        $restart = $false
        foreach ($setting in @(
            # Mixed mode: the Fabric gateway connection authenticates with a SQL login.
            @{ Path = $engine; Name = 'LoginMode'; Value = 2 }
            @{ Path = $tcp; Name = 'Enabled'; Value = 1 }
            @{ Path = $tcp; Name = 'ListenOnAllIPs'; Value = 1 }
            @{ Path = "$tcp\IPAll"; Name = 'TcpPort'; Value = '1433' }
            @{ Path = "$tcp\IPAll"; Name = 'TcpDynamicPorts'; Value = '' }
        )) {
            if ((Get-ItemPropertyValue $setting.Path -Name $setting.Name) -ne $setting.Value) {
                Set-ItemProperty @setting
                $restart = $true
            }
        }
        if ($PhaseSecret.Length -lt 12 -or $Config.mirrorLoginSid -notmatch '^0x[0-9A-F]{32}$') { throw 'Invalid mirror login settings.' }
        Set-Service SQLSERVERAGENT -StartupType Automatic
        if ((Get-Service MSSQLSERVER).Status -ne 'Running') { Start-Service MSSQLSERVER }
        $app = 'AgLab'
        $singleUser = (Invoke-Sql '.' "SELECT IS_SRVROLEMEMBER(N'sysadmin') AS S").Rows[0].S -ne 1
        if ($singleUser) {
            $app = 'AgLabBootstrap'
            Stop-Service SQLSERVERAGENT, MSSQLSERVER -Force
            & net.exe start MSSQLSERVER "/m$app" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'SQL Server did not start in single-user mode.' }
        }
        try {
            $name = (Invoke-Sql '.' 'SELECT @@SERVERNAME AS Name' -AppName $app).Rows[0].Name
            if ($name -ne $env:COMPUTERNAME) {
                # The image was generalized under another host name; replica names must match @@SERVERNAME.
                $null = Invoke-Sql '.' "EXEC sp_dropserver @server = N'$name'; EXEC sp_addserver @server = N'$env:COMPUTERNAME', @local = 'local';" -AppName $app
                $restart = $true
            }
            $null = Invoke-Sql '.' -AppName $app -Query @"
DECLARE @Sql nvarchar(max);
IF SUSER_ID(@AdminLogin) IS NULL
BEGIN
    SET @Sql = N'CREATE LOGIN ' + QUOTENAME(@AdminLogin) + N' FROM WINDOWS';
    EXEC (@Sql);
END;
SET @Sql = N'ALTER SERVER ROLE sysadmin ADD MEMBER ' + QUOTENAME(@AdminLogin);
EXEC (@Sql);
-- The WSFC resource DLL connects as SYSTEM for availability group health detection.
IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
GRANT ALTER ANY AVAILABILITY GROUP, CONNECT SQL, VIEW SERVER STATE TO [NT AUTHORITY\SYSTEM];
-- Same SID on every replica, so the database user replicated by the AG maps to the local login.
SET @Sql = CASE WHEN SUSER_ID(@MirrorLogin) IS NULL
    THEN N'CREATE LOGIN ' + QUOTENAME(@MirrorLogin) + N' WITH PASSWORD = ' + QUOTENAME(@Password, '''') +
         N', SID = $($Config.mirrorLoginSid), CHECK_POLICY = ON'
    ELSE N'ALTER LOGIN ' + QUOTENAME(@MirrorLogin) + N' WITH PASSWORD = ' + QUOTENAME(@Password, '''') END;
EXEC (@Sql);
IF SUSER_SID(@MirrorLogin) <> $($Config.mirrorLoginSid) THROW 51010, 'The mirror login exists with a different SID.', 1;
"@ @{ AdminLogin = $adminAccount; MirrorLogin = $Config.mirrorLogin; Password = $PhaseSecret }
        } finally {
            if ($singleUser -or $restart) {
                Stop-Service SQLSERVERAGENT -Force -ErrorAction SilentlyContinue
                & net.exe stop MSSQLSERVER /y | Out-Null
                Start-Service MSSQLSERVER
            }
            Start-Service SQLSERVERAGENT
        }
        Format-Rows (Invoke-Sql '.' @'
SELECT @@SERVERNAME AS ServerName, CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly')) AS WindowsOnly,
       CONVERT(sysname, SERVERPROPERTY('ProductVersion')) AS Version, CONVERT(sysname, SERVERPROPERTY('Edition')) AS Edition,
       IS_SRVROLEMEMBER(N'sysadmin', @AdminLogin) AS AdminIsSysadmin, SUSER_SID(@MirrorLogin) AS MirrorSid
'@ @{ AdminLogin = $adminAccount; MirrorLogin = $Config.mirrorLogin })
    }
    Cluster {
        if (!(Get-Cluster -ErrorAction SilentlyContinue)) {
            New-Cluster -Name $Config.cluster -Node $Config.nodes -StaticAddress $Config.clusterIp -NoStorage | Out-String
        }
        Get-ClusterNode | Format-Table Name, State -AutoSize | Out-String
    }
    Quorum {
        Set-ClusterQuorum -FileShareWitness "\\$($Config.dc)\AgWitness" | Out-String
    }
    Hadr {
        if (!(Get-Cluster -ErrorAction SilentlyContinue)) { throw 'The node must be a WSFC member before HADR is enabled.' }
        $enabled = (Invoke-Sql '.' "SELECT CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS V").Rows[0].V
        if ($enabled -ne 1) {
            $setting = Get-CimInstance -Namespace root\Microsoft\SqlServer\ComputerManagement16 -ClassName HADRServiceSettings |
                Where-Object InstanceName -eq 'MSSQLSERVER'
            if (!$setting) { throw 'HADRServiceSettings WMI instance not found.' }
            $result = Invoke-CimMethod -InputObject $setting -MethodName ChangeHADRService -Arguments @{ HADRServiceEnabled = [uint32]1 }
            if ($result.ReturnValue -ne 0) { throw "ChangeHADRService returned $($result.ReturnValue)." }
            Restart-Service MSSQLSERVER -Force
            Start-Service SQLSERVERAGENT
            $enabled = (Invoke-Sql '.' "SELECT CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS V").Rows[0].V
            if ($enabled -ne 1) { throw 'HADR is still disabled after the service restart.' }
        }
        # Marketplace SQL Server runs as NT Service\MSSQLSERVER, which authenticates to the partner as the computer account.
        $partner = @($Config.nodes | Where-Object { $_ -ne $env:COMPUTERNAME })
        if ($partner.Count -ne 1) { throw 'Could not identify the partner replica.' }
        $null = Invoke-Sql '.' @'
IF NOT EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints)
    CREATE ENDPOINT [Hadr_endpoint] STATE = STARTED AS TCP (LISTENER_PORT = 5022)
    FOR DATABASE_MIRRORING (ROLE = ALL, AUTHENTICATION = WINDOWS NEGOTIATE, ENCRYPTION = REQUIRED ALGORITHM AES);
DECLARE @Sql nvarchar(max);
IF SUSER_ID(@Partner) IS NULL
BEGIN
    SET @Sql = N'CREATE LOGIN ' + QUOTENAME(@Partner) + N' FROM WINDOWS';
    EXEC (@Sql);
END;
SET @Sql = N'GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO ' + QUOTENAME(@Partner);
EXEC (@Sql);
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'AlwaysOn_health')
BEGIN
    ALTER EVENT SESSION [AlwaysOn_health] ON SERVER WITH (STARTUP_STATE = ON);
    IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'AlwaysOn_health')
        ALTER EVENT SESSION [AlwaysOn_health] ON SERVER STATE = START;
END;
'@ @{ Partner = "$netbios\$($partner[0])`$" }
        Format-Rows (Invoke-Sql '.' "SELECT name, state_desc, port FROM sys.tcp_endpoints WHERE type_desc = 'DATABASE_MIRRORING'")
    }
    Primary {
        $batchDb = 'master'
        foreach ($batch in ($Config.sourceSql -split '(?im)^\s*GO\s*$')) {
            if (!$batch.Trim()) { continue }
            # Invoke-Sql opens one connection per batch, so carry the USE context forward explicitly.
            if ($batch -match '(?im)^\s*USE\s+\[?(\w+)\]?\s*;?\s*$') { $batchDb = $Matches[1] }
            $null = Invoke-Sql '.' $batch -Database $batchDb
        }
        $null = Invoke-Sql '.' @'
DECLARE @Sql nvarchar(max);
IF USER_ID(@LoginName) IS NULL
BEGIN
    SET @Sql = N'CREATE USER ' + QUOTENAME(@LoginName) + N' FOR LOGIN ' + QUOTENAME(@LoginName);
    EXEC (@Sql);
END;
SET @Sql = N'GRANT CONNECT, SELECT TO ' + QUOTENAME(@LoginName);
EXEC (@Sql);
IF IS_ROLEMEMBER(N'OrdersCdcReaders', @LoginName) <> 1
BEGIN
    SET @Sql = N'ALTER ROLE OrdersCdcReaders ADD MEMBER ' + QUOTENAME(@LoginName);
    EXEC (@Sql);
END;
'@ @{ LoginName = $Config.mirrorLogin } -Database $db
        $exists = (Invoke-Sql '.' 'SELECT COUNT(*) AS N FROM sys.availability_groups WHERE name = @Ag' @{ Ag = $ag }).Rows[0].N
        if ($exists -eq 0) {
            # A full backup starts the log chain that automatic seeding requires; the copy is discarded.
            $null = Invoke-Sql '.' "ALTER DATABASE [$db] SET RECOVERY FULL; BACKUP DATABASE [$db] TO DISK = N'NUL';" -Timeout 600
            $replicas = ($Config.nodes | ForEach-Object {
                "N'$_' WITH (ENDPOINT_URL = N'TCP://$_.$($Config.domain):5022', AVAILABILITY_MODE = SYNCHRONOUS_COMMIT, " +
                "FAILOVER_MODE = AUTOMATIC, SEEDING_MODE = AUTOMATIC, SECONDARY_ROLE (ALLOW_CONNECTIONS = NO))"
            }) -join ",`n"
            $null = Invoke-Sql '.' "CREATE AVAILABILITY GROUP [$ag] WITH (AUTOMATED_BACKUP_PREFERENCE = PRIMARY, DB_FAILOVER = ON) FOR DATABASE [$db] REPLICA ON $replicas;"
        }
        Format-Rows (Invoke-Sql '.' 'SELECT g.name, rs.role_desc, rs.synchronization_health_desc FROM sys.availability_groups g JOIN sys.dm_hadr_availability_replica_states rs ON rs.group_id = g.group_id AND rs.is_local = 1')
    }
    Secondary {
        $joined = (Invoke-Sql '.' 'SELECT COUNT(*) AS N FROM sys.availability_groups WHERE name = @Ag' @{ Ag = $ag }).Rows[0].N
        if ($joined -eq 0) { $null = Invoke-Sql '.' "ALTER AVAILABILITY GROUP [$ag] JOIN;" }
        $null = Invoke-Sql '.' "ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;"
        $deadline = [DateTime]::UtcNow.AddMinutes(15)
        do {
            Start-Sleep -Seconds 5
            $state = (Invoke-Sql '.' 'SELECT MAX(synchronization_state_desc) AS S FROM sys.dm_hadr_database_replica_states WHERE is_local = 1 AND database_id = DB_ID(@Db)' @{ Db = $db }).Rows[0].S
        } while ($state -ne 'SYNCHRONIZED' -and [DateTime]::UtcNow -lt $deadline)
        if ($state -ne 'SYNCHRONIZED') { throw "Secondary database state: $state." }
        "Secondary $db is $state."
    }
    Listener {
        $exists = (Invoke-Sql '.' 'SELECT COUNT(*) AS N FROM sys.availability_group_listeners WHERE dns_name = @Name' @{ Name = $Config.sqlName }).Rows[0].N
        if ($exists -eq 0) {
            $null = Invoke-Sql '.' "ALTER AVAILABILITY GROUP [$ag] ADD LISTENER N'$($Config.sqlName)' (WITH IP ((N'$($Config.sqlIp)', N'255.255.255.192')), PORT = 1433);" -Timeout 300
        }
        # Azure delivers the listener address through the internal load balancer: the IP resource answers the
        # health probe on the node that owns it, and uses a host mask so it is not advertised on the subnet.
        $ip = @(Get-ClusterResource | Where-Object { $_.ResourceType -eq 'IP Address' -and $_.OwnerGroup.Name -eq $ag })
        $network = @(Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0')
        $agResource = @(Get-ClusterResource | Where-Object { $_.ResourceType -eq 'SQL Server Availability Group' -and $_.OwnerGroup.Name -eq $ag })
        if ($ip.Count -ne 1 -or $network.Count -ne 1 -or $agResource.Count -ne 1) { throw 'Listener IP, cluster network or AG resource is ambiguous.' }
        if ((($ip[0] | Get-ClusterParameter -Name ProbePort).Value) -ne $Config.probePort) {
            $ip[0] | Set-ClusterParameter -Multiple @{
                Address = $Config.sqlIp; ProbePort = $Config.probePort; SubnetMask = '255.255.255.255'
                Network = $network[0].Name; EnableDhcp = 0
            }
            $null = Stop-ClusterResource -InputObject $ip[0]
            $null = Start-ClusterResource -InputObject $agResource[0]
            Get-ClusterResource | Where-Object { $_.OwnerGroup.Name -eq $ag -and $_.State -ne 'Online' } | Start-ClusterResource | Out-Null
        }
        Get-ClusterResource | Where-Object { $_.OwnerGroup.Name -eq $ag } | Format-Table Name, ResourceType, State, OwnerNode -AutoSize | Out-String -Width 200
        "Probe listening: $([bool](Get-NetTCPConnection -LocalPort $Config.probePort -State Listen -ErrorAction SilentlyContinue))"
    }
    CdcJobs {
        # CDC capture and cleanup are SQL Agent jobs in msdb, which an availability group does not replicate.
        # sp_cdc_add_job needs a writable database, so it runs on each replica while that replica is primary.
        $primary = (Invoke-Sql '.' 'SELECT ISNULL(sys.fn_hadr_is_primary_replica(@Db), 0) AS P' @{ Db = $db }).Rows[0].P
        if ($primary) {
            # msdb.dbo.cdc_jobs only exists after sp_cdc_add_job has run once on this instance.
            $hasTable = (Invoke-Sql '.' "SELECT CASE WHEN OBJECT_ID(N'msdb.dbo.cdc_jobs') IS NULL THEN 0 ELSE 1 END AS T").Rows[0].T
            if (!$hasTable) {
                $null = Invoke-Sql '.' "EXEC sys.sp_cdc_add_job @job_type = N'capture', @pollinginterval = 1;" -Database $db
            }
            $null = Invoke-Sql '.' @'
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'capture')
    EXEC sys.sp_cdc_add_job @job_type = N'capture', @pollinginterval = 1;
ELSE IF (SELECT pollinginterval FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'capture') <> 1
    EXEC sys.sp_cdc_change_job @job_type = N'capture', @pollinginterval = 1;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'cleanup')
    EXEC sys.sp_cdc_add_job @job_type = N'cleanup';
'@ -Database $db
        }
        # Every 10 seconds (the SQL Agent minimum) the guard enables the CDC jobs on the primary, starts the
        # capture job there, and disables and stops them on a secondary, as Microsoft recommends for CDC on AGs.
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
        $null = Invoke-Sql '.' @'
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Job) EXEC msdb.dbo.sp_delete_job @job_name = @Job;
DECLARE @Owner sysname = SUSER_SNAME(0x01);
EXEC msdb.dbo.sp_add_job @job_name = @Job, @owner_login_name = @Owner,
    @description = N'Keeps the CDC capture and cleanup jobs active only on the primary replica.';
EXEC msdb.dbo.sp_add_jobstep @job_name = @Job, @step_name = N'Align CDC jobs with the replica role',
    @subsystem = N'TSQL', @database_name = N'master', @command = @Command;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @Job, @name = N'Every 10 seconds', @freq_type = 4, @freq_interval = 1,
    @freq_subday_type = 2, @freq_subday_interval = 10;
EXEC msdb.dbo.sp_add_jobserver @job_name = @Job;
'@ @{ Job = $guardJob; Command = $guard }
        "Primary: $primary"
        Format-Rows (Invoke-Sql '.' "SELECT name, enabled FROM msdb.dbo.sysjobs WHERE name LIKE N'cdc.%' OR name = @Job" @{ Job = $guardJob })
    }
    Health {
        Format-Rows (Invoke-Sql '.' @'
SELECT @@SERVERNAME AS Replica, ISNULL(sys.fn_hadr_is_primary_replica(@Db), 0) AS IsPrimary, j.name AS Job, j.enabled AS Enabled,
       CASE WHEN a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL THEN 1 ELSE 0 END AS Running,
       a.start_execution_date AS LastStart
FROM msdb.dbo.sysjobs AS j
LEFT JOIN msdb.dbo.sysjobactivity AS a ON a.job_id = j.job_id AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
WHERE j.name LIKE N'cdc.%' OR j.name = @Job
'@ @{ Db = $db; Job = $guardJob })
    }
    Workload {
        # Paced synthetic I/U/D cycles through the listener. Each operation keeps its GUID across retries,
        # so ApplyOrderChange stays idempotent when a commit is acknowledged during a failover.
        $src = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
            'Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=4;Pooling=False')
        $src['Data Source'] = $listener
        $src['Initial Catalog'] = $db
        # Network and failover errors, plus the AG errors raised while a replica changes role.
        $transient = -2,20,53,64,121,233,258,921,922,976,978,983,1205,3906,4060,10053,10054,10060,11001,35374,40613
        $connection = $null
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $interval = 1000.0 / $Config.workloadRate
        $ops = 0; $retries = 0; $maxOutageMs = 0; $outageStartUtc = $null; $nodes = @{}; $transitions = @()
        $lastNode = $null; $cycle = 0
        while ($clock.Elapsed.TotalSeconds -lt $Config.workloadSeconds) {
            $a = $Config.firstOrderId + 2 * $cycle; $b = $a + 1; $cycle++
            foreach ($step in @(@('I', $a, 10), @('U', $a, 11.25), @('I', $b, 12), @('D', $a, 0))) {
                $operationId = [guid]::NewGuid()
                $outage = $null
                while ($true) {
                    try {
                        if (!$connection -or $connection.State -ne 'Open') {
                            if ($connection) { $connection.Dispose() }
                            $connection = [System.Data.SqlClient.SqlConnection]::new($src.ConnectionString)
                            $connection.Open()
                        }
                        $cmd = $connection.CreateCommand()
                        $cmd.CommandText = 'EXEC dbo.ApplyOrderChange @OperationId,@OrderId,@Operation,@Amount'
                        $cmd.CommandTimeout = 10
                        [void]$cmd.Parameters.AddWithValue('@OperationId', $operationId)
                        [void]$cmd.Parameters.AddWithValue('@OrderId', [int]$step[1])
                        [void]$cmd.Parameters.AddWithValue('@Operation', [string]$step[0])
                        [void]$cmd.Parameters.AddWithValue('@Amount', [decimal]$step[2])
                        $node = [string]$cmd.ExecuteScalar()
                        $cmd.Dispose()
                        break
                    } catch {
                        $cause = $_.Exception.GetBaseException()
                        if ($cause -isnot [System.Data.SqlClient.SqlException] -and $cause -isnot [ComponentModel.Win32Exception] -and
                            $cause -isnot [InvalidOperationException]) { throw }
                        if ($cause -is [System.Data.SqlClient.SqlException] -and $cause.Number -notin $transient) { throw }
                        if (!$outage) { $outage = [Diagnostics.Stopwatch]::StartNew(); $outageStart = [DateTime]::UtcNow }
                        if ($outage.Elapsed.TotalSeconds -gt 600) { throw "Source unavailable for 600 s: $($cause.Message)" }
                        $retries++
                        if ($connection) { $connection.Dispose(); $connection = $null }
                        Start-Sleep -Milliseconds 500
                    }
                }
                if ($outage -and $outage.ElapsedMilliseconds -gt $maxOutageMs) {
                    $maxOutageMs = $outage.ElapsedMilliseconds; $outageStartUtc = $outageStart.ToString('o')
                }
                $ops++
                $nodes[$node] = 1 + [int]$nodes[$node]
                if ($node -ne $lastNode) { $transitions += "$([DateTime]::UtcNow.ToString('o')) $node"; $lastNode = $node }
                $sleep = [int]($ops * $interval - $clock.ElapsedMilliseconds)
                if ($sleep -gt 0) { Start-Sleep -Milliseconds $sleep }
            }
        }
        if ($connection) { $connection.Dispose() }
        [pscustomobject]@{
            operations = $ops; cycles = $cycle; lastOrderId = $Config.firstOrderId + 2 * $cycle - 1
            seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1); retries = $retries
            maxClientOutageMs = $maxOutageMs; maxOutageStartUtc = $outageStartUtc
            nodes = ($nodes.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ','
            ownerChanges = $transitions -join ' | '
        } | ConvertTo-Json -Compress
    }
    CdcCleanup {
        # Deletes run in batches that commit on their own, so a timeout keeps the progress made; rerun to continue.
        Format-Rows (Invoke-Sql $listener $Config.cdcCleanupSql -Parameters @{ KeepMinutes = [int]$Config.keepMinutes } `
            -Database $db -Timeout 1500)
    }
    Status {
        Format-Rows (Get-Replicas)
        (Invoke-Sql $listener @'
SELECT @@SERVERNAME AS ServerName,
       CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly')) AS WindowsAuthOnly,
       CONVERT(sysname, SERVERPROPERTY('ProductVersion')) AS Version,
       (SELECT pollinginterval FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'capture') AS CdcPollingSeconds,
       (SELECT MAX(end_time) FROM sys.dm_cdc_log_scan_sessions) AS LastCdcScan,
       (SELECT MAX(tran_end_time) FROM cdc.lsn_time_mapping) AS LastCapturedCommit,
       (SELECT MAX(CommittedAtUtc) FROM dbo.LoadEvents) AS LastSourceCommitUtc,
       (SELECT COUNT(*) FROM dbo.Orders) AS Orders,
       (SELECT SUM(CONVERT(bigint, OrderId)) FROM dbo.Orders) AS OrderIdSum,
       (SELECT SUM(Amount) FROM dbo.Orders) AS AmountSum,
       (SELECT COUNT(*) FROM dbo.LoadEvents) AS LoadEvents,
       (SELECT MAX(EventId) FROM dbo.LoadEvents) AS MaxEventId,
       (SELECT SUM(reserved_page_count) / 128 FROM sys.dm_db_partition_stats WHERE object_id = OBJECT_ID(N'dbo.Orders')) AS OrdersMb,
       (SELECT SUM(ps.row_count) FROM sys.dm_db_partition_stats AS ps JOIN sys.tables AS t ON t.object_id = ps.object_id
         WHERE t.schema_id = SCHEMA_ID(N'cdc') AND t.name LIKE N'%[_]CT' AND ps.index_id IN (0, 1)) AS CdcChangeRows,
       (SELECT retention FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'cleanup') AS CdcRetentionMinutes,
       (SELECT is_disabled FROM sys.server_principals WHERE sid = 0x01) AS SaDisabled,
       (SELECT COUNT(*) FROM sys.server_principals WHERE name = @Login) AS MirrorLogin
'@ @{ Login = $Config.mirrorLogin } -Database $db -Timeout 300) | Format-List | Out-String
    }
    Failover {
        # Planned manual failover without data loss: issued on the synchronized secondary.
        $replicas = Get-Replicas
        $old = @($replicas | Where-Object Role -eq 'PRIMARY')
        $target = @($replicas | Where-Object { $_.Role -eq 'SECONDARY' -and $_.DbState -eq 'SYNCHRONIZED' })
        if ($old.Count -ne 1 -or $target.Count -lt 1) { throw "No synchronized secondary to fail over to.`n$(Format-Rows $replicas)" }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $null = Invoke-Sql "tcp:$($target[0].Replica).$($Config.domain),1433" "ALTER AVAILABILITY GROUP [$ag] FAILOVER;" -Timeout 300
        $command = $clock.Elapsed.TotalSeconds
        do {
            try { $now = (Invoke-Sql $listener 'SELECT @@SERVERNAME AS N').Rows[0].N } catch { $now = $null }
            if ($now -ne $target[0].Replica) { Start-Sleep -Milliseconds 500 }
        } while ($now -ne $target[0].Replica -and $clock.Elapsed.TotalSeconds -lt 180)
        "$($old[0].Replica) -> $now; FAILOVER command $([math]::Round($command, 1)) s; listener on new primary after $([math]::Round($clock.Elapsed.TotalSeconds, 1)) s"
    }
    Relax {
        # With a replica down, CDC capture cannot pass the log that the synchronous secondary has not hardened.
        # Switching the missing replica to asynchronous commit plus trace flag 1448 lets capture move on.
        $replicas = Get-Replicas
        foreach ($replica in @($replicas | Where-Object Role -ne 'PRIMARY')) {
            $null = Invoke-Sql $listener "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$($replica.Replica)' WITH (FAILOVER_MODE = MANUAL); ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$($replica.Replica)' WITH (AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT);"
        }
        $null = Invoke-Sql $listener 'DBCC TRACEON (1448, -1);'
        Format-Rows (Get-Replicas)
    }
    Restore {
        foreach ($replica in (Get-Replicas).Rows) {
            $null = Invoke-Sql $listener "ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$($replica.Replica)' WITH (AVAILABILITY_MODE = SYNCHRONOUS_COMMIT); ALTER AVAILABILITY GROUP [$ag] MODIFY REPLICA ON N'$($replica.Replica)' WITH (FAILOVER_MODE = AUTOMATIC);"
        }
        foreach ($node in $Config.nodes) {
            try { $null = Invoke-Sql "tcp:$node.$($Config.domain),1433" 'DBCC TRACEOFF (1448, -1);' } catch { "$node`: $($_.Exception.Message)" }
        }
        Format-Rows (Get-Replicas)
    }
    StressSetup {
        & ([scriptblock]::Create($Config.stressGuest)) Setup $Config $listener $db @($Config.nodes | ForEach-Object { "tcp:$_.$($Config.domain),1433" })
    }
    Stress {
        & ([scriptblock]::Create($Config.stressGuest)) Run $Config $listener $db @()
    }
    Diagnose {
        Format-Rows (Get-Replicas)
        foreach ($node in $Config.nodes) {
            "--- $node"
            try {
                Format-Rows (Invoke-Sql "tcp:$node.$($Config.domain),1433" @'
SELECT sqlserver_start_time, SYSUTCDATETIME() AS NowUtc,
       (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states WHERE is_local = 1 AND is_primary_replica = 1) AS PrimaryDbs
FROM sys.dm_os_sys_info
'@)
                $log = Invoke-Sql "tcp:$node.$($Config.domain),1433" 'EXEC master.dbo.xp_readerrorlog 0, 1'
                # Run Command keeps only the last ~4 KB of output: show the role-change lines only.
                $log | Where-Object { $_.Text -match 'changing roles|availability group|Change Data Capture|lease' } |
                    Select-Object -Last 6 | ForEach-Object { "$($_.LogDate.ToString('s')) $($_.Text.Substring(0, [math]::Min(150, $_.Text.Length)))" }
            } catch { "unreachable: $($_.Exception.GetBaseException().Message)" }
        }
    }
}
