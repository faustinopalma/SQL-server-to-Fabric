param($Phase, $Config, $Admin, $AdminPassword, $Service, $ServicePassword, $AnalyticsToken)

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
                -Protocol TCP -LocalPort 1433 -RemoteAddress '10.77.0.0/26' -Action Allow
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
        if (!(Test-Path $mediaDir) -or @(Get-ChildItem $mediaDir -Filter '*.iso').Count -ne 1) {
            throw 'Stage one official SQL Server 2022 Developer ISO before sharing it.'
        }
        if (!(Get-SmbShare -Name FciSqlMedia -ErrorAction SilentlyContinue)) {
            $null = New-SmbShare -Name FciSqlMedia -Path $mediaDir -ReadAccess $adminAccount
        }
    }
    CopyMedia {
        [void](New-Item $mediaDir -ItemType Directory -Force)
        $staged = @(Get-ChildItem "\\$($Config.dc)\FciSqlMedia" -Filter '*.iso')
        if ($staged.Count -ne 1) { throw 'Expected one SQL Server ISO in the DC media share.' }
        $destination = Join-Path $mediaDir $staged[0].Name
        Copy-Item $staged[0].FullName $destination -Force
        if ((Get-FileHash $destination).Hash -ne (Get-FileHash $staged[0].FullName).Hash) {
            throw 'The downloaded SQL Server ISO differs from the staged copy.'
        }
    }
    { $_ -in 'Install','AddNode' } {
        $localSql = Get-Service MSSQLSERVER -ErrorAction SilentlyContinue
        if ($localSql) { throw 'SQL Server is already installed on this node; verify setup state before retrying.' }
        if (!(Test-Path $mediaDir)) { throw 'Stage one SQL Server 2022 Developer ISO before running Setup.' }
        $iso = @(Get-ChildItem $mediaDir -Filter '*.iso')
        if ($iso.Count -ne 1) { throw 'Stage one SQL Server 2022 Developer ISO before running Setup.' }
        $mount = Mount-DiskImage -ImagePath $iso[0].FullName -PassThru
        try {
            $drive = ($mount | Get-Volume).DriveLetter
            $setup = "${drive}:\setup.exe"
            if ((Get-AuthenticodeSignature $setup).Status -ne 'Valid') { throw 'SQL Server setup signature is invalid.' }
            $args = @('/Q','/IACCEPTSQLSERVERLICENSETERMS','/UpdateEnabled=False','/INSTANCENAME=MSSQLSERVER')
            if ($Phase -eq 'Install') {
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
                    "/SQLSVCACCOUNT=$serviceAccount", "/AGTSVCACCOUNT=$serviceAccount")
            } else {
                $args += '/ACTION=AddNode'
            }
            $args += @("/SQLSVCPASSWORD=$ServicePassword", "/AGTSVCPASSWORD=$ServicePassword")
            $process = Start-Process $setup -ArgumentList $args -Wait -PassThru
            if ($process.ExitCode -notin 0,3010) { throw "SQL Server Setup exited with $($process.ExitCode); see Setup Bootstrap logs." }
            if ($process.ExitCode -eq 3010) { 'Reboot required.' }
        } finally { Dismount-DiskImage -ImagePath $iso[0].FullName }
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
        } finally { $sql.Dispose() }
    }
    Exercise {
        & ([scriptblock]::Create($Config.exercise)) -Source "$($Config.sqlName).$($Config.domain)" `
            -FabricEndpoint $Config.analyticsEndpoint -MirrorName $Config.mirrorName -FirstOrderId $Config.firstOrderId `
            -Cycles 2 -FabricToken (ConvertTo-SecureString $AnalyticsToken -AsPlainText -Force)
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
