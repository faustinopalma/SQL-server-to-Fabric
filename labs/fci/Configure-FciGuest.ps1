param($Phase, $Config, $Admin, $AdminPassword, $Service, $ServicePassword, $PhaseSecret)

$ErrorActionPreference = 'Stop'
$netbios = $Config.domain.Split('.')[0].ToUpperInvariant()
$adminAccount = "$netbios\$Admin"
$serviceAccount = "$netbios\$Service"
$role = 'SQL Server (MSSQLSERVER)'
$mediaDir = 'C:\FciLab\SqlMedia'
switch ($Phase) {
    Domain {
        if (!(Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
            $null = Install-WindowsFeature AD-Domain-Services -IncludeManagementTools
            $safeMode = ConvertTo-SecureString $AdminPassword -AsPlainText -Force
            Get-LocalUser | Where-Object { $_.SID.Value -like '*-500' } | Set-LocalUser -Password $safeMode
            Install-ADDSForest -DomainName $Config.domain -DomainNetbiosName $netbios `
                -SafeModeAdministratorPassword $safeMode -InstallDns -NoRebootOnCompletion -Force
        }
    }
    Accounts {
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$Admin'")) {
            New-ADUser -Name $Admin -SamAccountName $Admin -Enabled $true `
                -AccountPassword (ConvertTo-SecureString $AdminPassword -AsPlainText -Force)
        }
        Add-ADGroupMember -Identity 'Domain Admins' -Members $Admin
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$Service'")) {
            New-ADUser -Name $Service -SamAccountName $Service -Enabled $true `
                -AccountPassword (ConvertTo-SecureString $ServicePassword -AsPlainText -Force)
        }
    }
    Join {
        $null = Install-WindowsFeature Failover-Clustering -IncludeManagementTools
        if (!(Get-NetFirewallRule -Name FciLabSql -ErrorAction SilentlyContinue)) {
            $null = New-NetFirewallRule -Name FciLabSql -DisplayName 'FCI lab SQL' -Direction Inbound `
                -Protocol TCP -LocalPort 1433 -RemoteAddress @('10.77.0.0/26', '10.77.0.64/28') -Action Allow
            $null = New-NetFirewallRule -Name FciLabProbe -DisplayName 'FCI lab load balancer probe' -Direction Inbound `
                -Protocol TCP -LocalPort 59999 -RemoteAddress '168.63.129.16' -Action Allow
        }
        if (!(Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
            $adapter = Get-NetIPConfiguration | Where-Object IPv4DefaultGateway | Select-Object -First 1
            Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ServerAddresses $Config.dcIp
            $auth = [pscredential]::new($adminAccount, (ConvertTo-SecureString $AdminPassword -AsPlainText -Force))
            Add-Computer -DomainName $Config.domain -Credential $auth
        }
    }
    Cluster {
        if (!(Get-Cluster -ErrorAction SilentlyContinue)) {
            New-Cluster -Name $Config.cluster -Node $Config.nodes -StaticAddress $Config.clusterIp -NoStorage
        }
        if (@(Get-ClusterResource | Where-Object ResourceType -eq 'Physical Disk').Count -eq 0) {
            $target = @(Get-Disk | Where-Object { $_.Size -eq 256GB -and !$_.IsBoot -and !$_.IsSystem })
            if ($target.Count -ne 1) { throw 'Expected exactly one Azure shared disk.' }
            if ($target[0].PartitionStyle -eq 'RAW') {
                $target[0] | Set-Disk -IsOffline $false
                $target[0] | Set-Disk -IsReadOnly $false
                $target[0] | Initialize-Disk -PartitionStyle GPT -PassThru |
                    New-Partition -UseMaximumSize -DriveLetter S |
                    Format-Volume -FileSystem NTFS -NewFileSystemLabel SqlShared -Confirm:$false
            }
            $shared = @(Get-ClusterAvailableDisk | Where-Object Number -eq $target[0].Number)
            if ($shared.Count -ne 1) { throw 'The initialized disk is not eligible for WSFC.' }
            $shared[0] | Add-ClusterDisk
        }
    }
    Witness {
        $clusterAccount = "$netbios\$($Config.cluster)`$"
        $folder = 'C:\FciLab\Witness'
        [void](New-Item $folder -ItemType Directory -Force)
        if (!(Get-NetFirewallRule -Name FciLabWitness -ErrorAction SilentlyContinue)) {
            $null = New-NetFirewallRule -Name FciLabWitness -DisplayName 'FCI lab file share witness' `
                -Direction Inbound -Protocol TCP -LocalPort 445 -RemoteAddress '10.77.0.0/26' -Action Allow
        }
        $acl = Get-Acl $folder
        $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $clusterAccount, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl $folder $acl
        if (!(Get-SmbShare -Name FciWitness -ErrorAction SilentlyContinue)) {
            New-SmbShare -Name FciWitness -Path $folder -ChangeAccess $clusterAccount
        }
    }
    ShareMedia {
        # Runs on the temporary Marketplace SQL Server 2022 Developer VM, which ships the setup folder.
        $source = 'C:\SQLServerFull'
        if ((Get-AuthenticodeSignature "$source\setup.exe").Status -ne 'Valid') { throw 'Marketplace SQL setup media is missing or unsigned.' }
        if (!(Get-SmbShare -Name FciSqlMedia -ErrorAction SilentlyContinue)) {
            $null = New-SmbShare -Name FciSqlMedia -Path $source -ReadAccess "$env:COMPUTERNAME\$Admin"
        }
        if (!(Get-NetFirewallRule -Name FciLabMedia -ErrorAction SilentlyContinue)) {
            $null = New-NetFirewallRule -Name FciLabMedia -DisplayName 'FCI lab SQL media share' -Direction Inbound `
                -Protocol TCP -LocalPort 445 -RemoteAddress '10.77.0.0/26' -Action Allow
        }
    }
    CopyMedia {
        $share = "\\$($Config.mediaIp)\FciSqlMedia"
        $null = net use $share /user:"$($Config.mediaHost)\$Admin" $AdminPassword
        try {
            $null = robocopy $share $mediaDir /MIR /R:2 /W:5 /NP /NFL /NDL
            if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE." }
            $expected = Get-ChildItem $share -Recurse -File | Measure-Object Length -Sum
            $copied = Get-ChildItem $mediaDir -Recurse -File | Measure-Object Length -Sum
            if ($expected.Count -ne $copied.Count -or $expected.Sum -ne $copied.Sum) { throw 'Copied SQL media differs from the share.' }
        } finally { $null = net use $share /delete /y }
        if ((Get-AuthenticodeSignature "$mediaDir\setup.exe").Status -ne 'Valid') { throw 'Copied SQL setup signature is invalid.' }
        "$($copied.Count) files, $([math]::Round($copied.Sum / 1MB)) MB"
    }
    { $_ -in 'Install','AddNode' } {
        $localSql = Get-Service MSSQLSERVER -ErrorAction SilentlyContinue
        if ($localSql) { throw 'SQL Server is already installed on this node; verify setup state before retrying.' }
        $setup = Join-Path $mediaDir 'setup.exe'
        if (!(Test-Path $setup)) { throw 'Run CopyMedia before running Setup.' }
        if ((Get-AuthenticodeSignature $setup).Status -ne 'Valid') { throw 'SQL Server setup signature is invalid.' }
        & {
            $args = @('/Q','/IACCEPTSQLSERVERLICENSETERMS','/UpdateEnabled=False','/INSTANCENAME=MSSQLSERVER')
            if ($Phase -eq 'Install') {
                # SQL Setup rule Cluster_VerifyForErrors requires a recent WSFC validation report.
                $validation = Test-Cluster -Node $Config.nodes -WarningAction SilentlyContinue
                "Cluster validation report: $($validation.FullName)"
                Set-ClusterQuorum -FileShareWitness "\\$($Config.dc)\FciWitness"
                $disk = @(Get-ClusterResource | Where-Object ResourceType -eq 'Physical Disk')
                if ($disk.Count -ne 1) { throw 'Expected one clustered data disk.' }
                Move-ClusterGroup -Name $disk[0].OwnerGroup -Node $env:COMPUTERNAME -Wait 60
                $network = @(Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0')
                if ($network.Count -ne 1) { throw 'Expected one FCI cluster network.' }
                $args += @('/ACTION=InstallFailoverCluster','/FEATURES=SQLENGINE',
                    "/FAILOVERCLUSTERNETWORKNAME=$($Config.sqlName)", "/FAILOVERCLUSTERGROUP=`"$role`"",
                    "/FAILOVERCLUSTERDISKS=`"$($disk[0].Name)`"",
                    "/FAILOVERCLUSTERIPADDRESSES=`"IPv4;$($Config.sqlIp);$($network[0].Name);255.255.255.192`"",
                    '/INSTALLSQLDATADIR=S:\SqlData', "/SQLSYSADMINACCOUNTS=$adminAccount",
                    # Mixed mode: the Fabric VNet data gateway authenticates with a SQL login. sa is disabled in source.sql.
                    '/SECURITYMODE=SQL', "/SAPWD=$ServicePassword",
                    "/SQLSVCACCOUNT=$serviceAccount", "/AGTSVCACCOUNT=$serviceAccount")
            } else {
                $args += '/ACTION=AddNode'
            }
            $args += @("/SQLSVCPASSWORD=$ServicePassword", "/AGTSVCPASSWORD=$ServicePassword")
            $process = Start-Process $setup -ArgumentList $args -Wait -PassThru
            if ($process.ExitCode -notin 0,3010) { throw "SQL Server Setup exited with $($process.ExitCode); see Setup Bootstrap logs." }
            if ($process.ExitCode -eq 3010) { 'Reboot required.' }
        }
    }
    Endpoint {
        $group = Get-ClusterGroup -Name $role
        $ip = @($group | Get-ClusterResource | Where-Object ResourceType -eq 'IP Address')
        $network = @(Get-ClusterNetwork | Where-Object Address -eq '10.77.0.0')
        if ($ip.Count -ne 1 -or $network.Count -ne 1) { throw 'FCI IP resource or cluster network is ambiguous.' }
        Stop-ClusterGroup -InputObject $group -Wait 60
        $ip[0] | Set-ClusterParameter -Multiple @{
            Address = $Config.sqlIp; ProbePort = 59999; SubnetMask = '255.255.255.255'
            Network = $network[0].Name; EnableDhcp = 0
        }
        Start-ClusterGroup -InputObject $group -Wait 60
    }
    Initialize {
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            foreach ($batch in ($Config.sourceSql -split '(?im)^\s*GO\s*$')) {
                if (!$batch.Trim()) { continue }
                $cmd = $sql.CreateCommand()
                try {
                    $cmd.CommandText = $batch
                    [void]$cmd.ExecuteNonQuery()
                } finally { $cmd.Dispose() }
            }
            # SQL login used by the Fabric VNet data gateway connection (CONNECT, SELECT and the CDC gating role).
            $cmd = $sql.CreateCommand()
            try {
                $cmd.CommandText = @'
USE FciMirrorLab;
DECLARE @Quoted nvarchar(258) = QUOTENAME(@Password, '''');
DECLARE @Name nvarchar(258) = QUOTENAME(@LoginName);
DECLARE @Sql nvarchar(max);
IF @Quoted IS NULL OR @Name IS NULL THROW 51003, 'Invalid mirror login name or password.', 1;
SET @Sql = CASE WHEN SUSER_ID(@LoginName) IS NULL
    THEN N'CREATE LOGIN ' + @Name + N' WITH PASSWORD = ' + @Quoted + N', CHECK_POLICY = ON'
    ELSE N'ALTER LOGIN ' + @Name + N' WITH PASSWORD = ' + @Quoted END;
EXEC (@Sql);
IF USER_ID(@LoginName) IS NULL
BEGIN
    SET @Sql = N'CREATE USER ' + @Name + N' FOR LOGIN ' + @Name;
    EXEC (@Sql);
END;
SET @Sql = N'GRANT CONNECT, SELECT TO ' + @Name;
EXEC (@Sql);
IF IS_ROLEMEMBER(N'OrdersCdcReaders', @LoginName) <> 1
BEGIN
    SET @Sql = N'ALTER ROLE OrdersCdcReaders ADD MEMBER ' + @Name;
    EXEC (@Sql);
END;
'@
                [void]$cmd.Parameters.AddWithValue('@Password', $PhaseSecret)
                [void]$cmd.Parameters.AddWithValue('@LoginName', $Config.mirrorLogin)
                [void]$cmd.ExecuteNonQuery()
            } finally { $cmd.Dispose() }
        } finally { $sql.Dispose() }
    }
    Workload {
        # Paced synthetic I/U/D cycles through the virtual name. Each operation keeps its GUID across
        # retries, so ApplyOrderChange stays idempotent when a commit is acknowledged during a failover.
        $src = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
            'Initial Catalog=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True;Connect Timeout=4;Pooling=False')
        # Windows PowerShell adapts the builder as a dictionary, so use the keyword indexer.
        $src['Data Source'] = "tcp:$($Config.sqlName).$($Config.domain),1433"
        $transient = -2,20,53,64,121,233,258,1205,4060,10053,10054,10060,11001,40613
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
    Status {
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            $cmd = $sql.CreateCommand()
            # Full scans of Orders on a cold buffer pool after a failover can exceed the 30 s default.
            $cmd.CommandTimeout = 300
            $cmd.CommandText = @'
SELECT CONVERT(sysname, SERVERPROPERTY('ServerName')) AS ServerName,
       CONVERT(sysname, SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode,
       CONVERT(int, SERVERPROPERTY('IsClustered')) AS IsClustered,
       CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly')) AS WindowsAuthOnly,
       CONVERT(sysname, SERVERPROPERTY('ProductVersion')) AS Version,
       (SELECT pollinginterval FROM msdb.dbo.cdc_jobs WHERE database_id = DB_ID() AND job_type = N'capture') AS CdcPollingSeconds,
       (SELECT COUNT(*) FROM sys.dm_cdc_log_scan_sessions WHERE start_time > DATEADD(minute, -2, GETDATE())) AS RecentCdcScans,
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
       (SELECT COUNT(*) FROM sys.server_principals WHERE name = N'fabric_fci_reader') AS MirrorLogin;
'@
            $reader = $cmd.ExecuteReader()
            $table = [Data.DataTable]::new(); $table.Load($reader)
            $table | Format-List | Out-String
        } finally { $sql.Dispose() }
    }
    PublisherGrant {
        # Least-privilege login for the CDC publisher, which runs as SYSTEM on the DC (the computer account).
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            $cmd = $sql.CreateCommand()
            $cmd.CommandText = @'
DECLARE @Name nvarchar(258) = QUOTENAME(@LoginName);
DECLARE @Sql nvarchar(max);
IF SUSER_ID(@LoginName) IS NULL
BEGIN
    SET @Sql = N'CREATE LOGIN ' + @Name + N' FROM WINDOWS';
    EXEC (@Sql);
END;
IF USER_ID(@LoginName) IS NULL
BEGIN
    SET @Sql = N'CREATE USER ' + @Name + N' FOR LOGIN ' + @Name;
    EXEC (@Sql);
END;
IF IS_ROLEMEMBER(N'db_datareader', @LoginName) <> 1 BEGIN SET @Sql = N'ALTER ROLE db_datareader ADD MEMBER ' + @Name; EXEC (@Sql); END;
IF IS_ROLEMEMBER(N'OrdersCdcReaders', @LoginName) <> 1 BEGIN SET @Sql = N'ALTER ROLE OrdersCdcReaders ADD MEMBER ' + @Name; EXEC (@Sql); END;
SET @Sql = N'GRANT SELECT ON SCHEMA::cdc TO ' + @Name + N'; GRANT VIEW DATABASE STATE TO ' + @Name;
EXEC (@Sql);
SELECT p.name, p.type_desc, STRING_AGG(r.name, N',') AS roles
FROM sys.database_principals AS p
LEFT JOIN sys.database_role_members AS m ON m.member_principal_id = p.principal_id
LEFT JOIN sys.database_principals AS r ON r.principal_id = m.role_principal_id
WHERE p.name = @LoginName GROUP BY p.name, p.type_desc;
'@
            [void]$cmd.Parameters.AddWithValue('@LoginName', "$netbios\$($Config.dc.ToUpperInvariant())`$")
            $table = [Data.DataTable]::new(); $table.Load($cmd.ExecuteReader())
            $table | Format-List | Out-String
        } finally { $sql.Dispose() }
    }
    PublisherInstall {
        # ODBC Driver 18 (its installer bundles the VC++ runtime), the publisher binary, its configuration and a
        # SYSTEM scheduled task that restarts the process whenever it exits, like service recovery.
        $dir = 'C:\CdcPublisher'
        $task = 'CdcPublisher'
        [void](New-Item "$dir\logs" -ItemType Directory -Force)
        $null = icacls $dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F'
        if (!(Get-OdbcDriver -Name 'ODBC Driver 18 for SQL Server' -Platform '64-bit' -ErrorAction SilentlyContinue)) {
            $msi = "$env:TEMP\msodbcsql18.msi"
            Invoke-WebRequest $Config.odbcUrl -OutFile $msi -UseBasicParsing
            $p = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /quiet /norestart IACCEPTMSODBCSQLLICENSETERMS=YES" -Wait -PassThru
            if ($p.ExitCode -notin 0, 3010) { throw "ODBC Driver 18 setup failed with exit code $($p.ExitCode)." }
        }
        if (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $task }
        Get-Process cdc-publisher -ErrorAction SilentlyContinue | Stop-Process -Force
        Start-Sleep -Seconds 2
        Invoke-WebRequest $Config.publisherUrl -OutFile "$dir\cdc-publisher.exe" -UseBasicParsing
        Set-Content "$dir\publisher.toml" $Config.publisherToml -Encoding UTF8
        # Exit code 3 means every remaining table stopped on a fatal condition; retry slowly until an operator acts.
        Set-Content "$dir\run-publisher.cmd" -Encoding ASCII -Value @'
@echo off
cd /d C:\CdcPublisher
:loop
cdc-publisher.exe -c publisher.toml run >nul 2>>logs\stderr.log
if errorlevel 3 (timeout /t 300 /nobreak >nul) else (timeout /t 10 /nobreak >nul)
goto loop
'@
        $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c `"$dir\run-publisher.cmd`"" -WorkingDirectory $dir
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $null = Register-ScheduledTask -TaskName $task -Action $action -Settings $settings -Principal $principal `
            -Trigger (New-ScheduledTaskTrigger -AtStartup) -Force
        & "$dir\cdc-publisher.exe" --version
        & "$dir\cdc-publisher.exe" -c "$dir\publisher.toml" check 2>&1 | Out-String
    }
    PublisherChaos {
        # Source-side faults for the publisher tests: DDL on a captured table, a CDC retention gap, capture job stop/start.
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            $cmd = $sql.CreateCommand()
            $cmd.CommandTimeout = 1500
            $cmd.CommandText = switch ($Config.chaosAction) {
                'AddColumn' { "IF COL_LENGTH(N'dbo.Orders', N'PublisherTestNote') IS NULL ALTER TABLE dbo.Orders ADD PublisherTestNote nvarchar(20) NULL;" }
                'DropColumn' { "IF COL_LENGTH(N'dbo.Orders', N'PublisherTestNote') IS NOT NULL ALTER TABLE dbo.Orders DROP COLUMN PublisherTestNote;" }
                # Moves the low watermark of dbo_LoadEvents to the current maximum LSN and deletes everything below it.
                'RetentionGap' { "DECLARE @lsn binary(10) = sys.fn_cdc_get_max_lsn(); EXEC sys.sp_cdc_cleanup_change_table @capture_instance = N'dbo_LoadEvents', @low_water_mark = @lsn, @threshold = 100000;" }
                'StopCapture' { "EXEC sys.sp_cdc_stop_job @job_type = N'capture';" }
                'StartCapture' { "EXEC sys.sp_cdc_start_job @job_type = N'capture';" }
            }
            [void]$cmd.ExecuteNonQuery()
            $cmd.CommandText = @'
SELECT ci.capture_instance, CONVERT(char(20), ci.start_lsn, 2) AS min_lsn, CONVERT(char(20), sys.fn_cdc_get_max_lsn(), 2) AS max_lsn,
       (SELECT COUNT(*) FROM cdc.ddl_history AS d WHERE d.object_id = ci.source_object_id) AS ddl_entries,
       (SELECT COUNT(*) FROM sys.dm_cdc_log_scan_sessions WHERE start_time > DATEADD(minute, -2, GETDATE())) AS recent_scans
FROM cdc.change_tables AS ci;
'@
            $table = [Data.DataTable]::new(); $table.Load($cmd.ExecuteReader())
            "$($Config.chaosAction) done"
            $table | Format-Table -AutoSize | Out-String -Width 200
        } finally { $sql.Dispose() }
    }
    CdcCleanup {
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=FciMirrorLab;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            $cmd = $sql.CreateCommand()
            # Deletes run in batches that commit on their own, so a timeout keeps the progress made; rerun to continue.
            $cmd.CommandTimeout = 1500
            $cmd.CommandText = $Config.cdcCleanupSql
            [void]$cmd.Parameters.AddWithValue('@KeepMinutes', [int]$Config.keepMinutes)
            $table = [Data.DataTable]::new(); $table.Load($cmd.ExecuteReader())
            $table | Format-Table -AutoSize | Out-String -Width 200
        } finally { $sql.Dispose() }
    }
    Firewall {
        Set-NetFirewallRule -Name FciLabSql -RemoteAddress @('10.77.0.0/26', '10.77.0.64/28')
        (Get-NetFirewallRule -Name FciLabSql | Get-NetFirewallAddressFilter).RemoteAddress -join ','
    }
    Diagnose {
        # Read-only evidence for failover investigations: instance start, database files, data by node, recovery log.
        if (Get-Command Get-ClusterGroup -ErrorAction SilentlyContinue) {
            Get-ClusterGroup | Format-Table Name, OwnerNode, State -AutoSize | Out-String -Width 200
        }
        $server = "$($Config.sqlName).$($Config.domain)"
        $sql = [System.Data.SqlClient.SqlConnection]::new(
            "Server=tcp:${server},1433;Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
        try {
            $sql.Open()
            foreach ($query in @(
                "SELECT CONVERT(sysname, SERVERPROPERTY('ComputerNamePhysicalNetBIOS')) AS PhysicalNode, sqlserver_start_time, SYSUTCDATETIME() AS NowUtc FROM sys.dm_os_sys_info",
                "SELECT name, create_date, state_desc, recovery_model_desc AS rm, is_cdc_enabled AS cdc FROM sys.databases WHERE database_id > 4",
                "SELECT PhysicalNode, COUNT(*) AS Events, MIN(EventId) AS MinId, MAX(EventId) AS MaxId, MIN(CommittedAtUtc) AS FirstUtc, MAX(CommittedAtUtc) AS LastUtc FROM FciMirrorLab.dbo.LoadEvents GROUP BY PhysicalNode",
                "SELECT TOP (5) restore_date, destination_database_name, restore_type FROM msdb.dbo.restorehistory ORDER BY restore_date DESC",
                # Physical reads by index since the instance started: shows which objects miss the buffer pool.
                "SELECT TOP (6) OBJECT_SCHEMA_NAME(s.object_id, s.database_id) + '.' + OBJECT_NAME(s.object_id, s.database_id) AS Obj, s.index_id AS Ix, SUM(s.page_io_latch_wait_count) AS IoWaits, SUM(s.page_io_latch_wait_in_ms) AS IoWaitMs, SUM(s.range_scan_count) AS Scans FROM sys.dm_db_index_operational_stats(DB_ID('FciMirrorLab'), NULL, NULL, NULL) s GROUP BY s.database_id, s.object_id, s.index_id ORDER BY IoWaits DESC",
                "SELECT DB_NAME(f.database_id) AS Db, f.file_id AS F, f.num_of_reads AS Reads, f.num_of_bytes_read / 1048576 AS ReadMb, f.num_of_writes AS Writes, (SELECT committed_kb / 1024 FROM sys.dm_os_sys_info) AS SqlMemMb FROM sys.dm_io_virtual_file_stats(NULL, NULL) f WHERE f.num_of_reads > 1000")) {
                $cmd = $sql.CreateCommand(); $cmd.CommandText = $query
                $table = [Data.DataTable]::new(); $table.Load($cmd.ExecuteReader())
                $table | Format-Table -AutoSize | Out-String -Width 250
            }
            # Run Command keeps only the last ~4 KB of output: show the current log's key lines only.
            $cmd = $sql.CreateCommand()
            $cmd.CommandText = 'EXEC master.dbo.xp_readerrorlog 0, 1'
            $table = [Data.DataTable]::new(); $table.Load($cmd.ExecuteReader())
            '--- ERRORLOG 0'
            $table | Where-Object { $_.Text -match 'rolled|NETBIOS|Recovery completed for database' } |
                Select-Object -Last 12 | ForEach-Object { "$($_.LogDate.ToString('s')) $($_.Text.Substring(0, [math]::Min(140, $_.Text.Length)))" }
        } finally { $sql.Dispose() }
    }
    Exercise {
        & ([scriptblock]::Create($Config.exercise)) -Source "$($Config.sqlName).$($Config.domain)" `
            -FabricEndpoint $Config.analyticsEndpoint -MirrorName $Config.mirrorName -FirstOrderId $Config.firstOrderId `
            -Cycles 2 -FabricToken (ConvertTo-SecureString $PhaseSecret -AsPlainText -Force)
    }
    StressSetup {
        $vnn = "tcp:$($Config.sqlName).$($Config.domain),1433"
        & ([scriptblock]::Create($Config.stressGuest)) Setup $Config $vnn 'FciMirrorLab' @($vnn)
    }
    Stress {
        & ([scriptblock]::Create($Config.stressGuest)) Run $Config "tcp:$($Config.sqlName).$($Config.domain),1433" 'FciMirrorLab' @()
    }
    Move {
        $before = (Get-ClusterGroup -Name $role).OwnerNode.Name
        $target = @($Config.nodes | Where-Object { $_ -ne $before })
        if ($target.Count -ne 1) { throw 'Could not identify the other FCI node.' }
        $group = Move-ClusterGroup -Name $role -Node $target[0] -Wait 120
        if ($group.State -ne 'Online' -or $group.OwnerNode.Name -ne $target[0]) { throw 'FCI did not move to the other node.' }
        "$before -> $($group.OwnerNode.Name)"
    }
}
