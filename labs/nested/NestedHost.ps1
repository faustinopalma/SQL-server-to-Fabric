param([string]$Phase, $Cfg, $Sec)

# Host-side phases of the nested on-premises simulation. Runs as SYSTEM on the Azure host and drives
# the Hyper-V guests with PowerShell Direct; work that needs a full domain token runs in a guest
# scheduled task under ONPREM\Administrator (see Invoke-GuestTask).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$root = 'F:\Lab'
$mediaDir = "$root\Media"
$vmDir = "$root\VMs"
$baseVhd = "$vmDir\base-ws2022.vhdx"
$domain = $Cfg.domain
$netbios = $Cfg.netbios
$net = '192.168.50'
$guests = @(
    [pscustomobject]@{ Name = 'DC01';  Ip = "$net.10"; Cpu = 2; MemGb = 4;  Storage = @();                              DataGb = 0;   Dvd = 0 }
    [pscustomobject]@{ Name = 'SAN01'; Ip = "$net.20"; Cpu = 2; MemGb = 4;  Storage = @('192.168.51.20','192.168.52.20'); DataGb = 400; Dvd = 0 }
    [pscustomobject]@{ Name = 'SQLN1'; Ip = "$net.31"; Cpu = 4; MemGb = 16; Storage = @('192.168.51.31','192.168.52.31'); DataGb = 0;   Dvd = 2 }
    [pscustomobject]@{ Name = 'SQLN2'; Ip = "$net.32"; Cpu = 4; MemGb = 16; Storage = @('192.168.51.32','192.168.52.32'); DataGb = 0;   Dvd = 2 }
    [pscustomobject]@{ Name = 'GW01';  Ip = "$net.51"; Cpu = 2; MemGb = 8;  Storage = @();                              DataGb = 0;   Dvd = 0 }
    [pscustomobject]@{ Name = 'GW02';  Ip = "$net.52"; Cpu = 2; MemGb = 8;  Storage = @();                              DataGb = 0;   Dvd = 0 }
)
$instances = @(
    [pscustomobject]@{ Key = '22'; Instance = 'INST22'; Network = 'SQL22'; Ip = "$net.41"; Port = 14331; Account = 'svc-sql22'; Data = 'G'; Log = 'H'; Major = 16; Iso = 'SQL2022' }
    [pscustomobject]@{ Key = '25'; Instance = 'INST25'; Network = 'SQL25'; Ip = "$net.42"; Port = 14332; Account = 'svc-sql25'; Data = 'I'; Log = 'J'; Major = 17; Iso = 'SQL2025' }
)
function Secure([string]$s) { ConvertTo-SecureString $s -AsPlainText -Force }
$localAdmin = [pscredential]::new('Administrator', (Secure $Sec.admin))
$domainAdmin = [pscredential]::new("$netbios\Administrator", (Secure $Sec.admin))
function Write-Step([string]$m) { "[$([DateTime]::UtcNow.ToString('HH:mm:ss'))] $m" }

function Resolve-Cred([string]$Vm, [pscredential]$Credential) {
    # A bare local account name becomes ambiguous once a machine is promoted or joined; qualify it with the computer name.
    if ($Credential.UserName -notmatch '[\\@]') { return [pscredential]::new("$Vm\$($Credential.UserName)", $Credential.Password) }
    $Credential
}
function Wait-Guest([string]$Vm, [pscredential]$Credential, [int]$Minutes = 20) {
    $Credential = Resolve-Cred $Vm $Credential
    $deadline = [DateTime]::UtcNow.AddMinutes($Minutes)
    while ($true) {
        try {
            $r = Invoke-Command -VMName $Vm -Credential $Credential -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
            if ($r) { return }
        } catch { if ([DateTime]::UtcNow -gt $deadline) { throw "Guest $Vm not reachable with $($Credential.UserName): $($_.Exception.Message)" } }
        Start-Sleep -Seconds 10
    }
}
function Invoke-Guest([string]$Vm, [scriptblock]$Script, [object[]]$Arguments = @(), [pscredential]$Credential = $domainAdmin) {
    Invoke-Command -VMName $Vm -Credential (Resolve-Cred $Vm $Credential) -ScriptBlock $Script -ArgumentList $Arguments -ErrorAction Stop
}
function Restart-Guest([string]$Vm, [pscredential]$Credential = $domainAdmin) {
    Invoke-Guest $Vm { shutdown.exe /r /t 3 /f | Out-Null } -Credential $Credential
    Start-Sleep -Seconds 45
    Wait-Guest $Vm $Credential
}
# Runs a script in the guest as an elevated scheduled task under ONPREM\Administrator with a stored
# password, so the task holds a full token and network credentials (cluster and SQL Setup need both).
function Invoke-GuestTask([string]$Vm, [string]$ScriptText, $Data, [int]$Minutes = 75) {
    $json = $Data | ConvertTo-Json -Depth 6 -Compress
    Invoke-Guest $Vm {
        param($ScriptText, $Json, $Password, $Netbios, $Minutes)
        $dir = 'C:\Lab\Task'
        [void](New-Item $dir -ItemType Directory -Force)
        $null = icacls $dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F'
        $out = "$dir\task.out"
        Remove-Item $out -ErrorAction SilentlyContinue
        Set-Content "$dir\task.json" $Json -Encoding UTF8
        $wrapper = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Data = Get-Content -Raw 'C:\Lab\Task\task.json' | ConvertFrom-Json
Remove-Item 'C:\Lab\Task\task.json' -Force
$text = try { (& ([scriptblock]::Create((Get-Content -Raw 'C:\Lab\Task\body.ps1'))) $Data 2>&1 | Out-String -Width 220) + 'TASK_OK' } catch { 'TASK_ERROR: ' + $_.Exception.GetBaseException().Message + ' @ ' + $_.InvocationInfo.PositionMessage }
Set-Content -Path 'C:\Lab\Task\task.out' -Value $text -Encoding UTF8
'@
        Set-Content "$dir\body.ps1" $ScriptText -Encoding UTF8
        Set-Content "$dir\wrapper.ps1" $wrapper -Encoding UTF8
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\Lab\Task\wrapper.ps1'
        $null = Register-ScheduledTask -TaskName LabTask -Action $action -User "$Netbios\Administrator" -Password $Password -RunLevel Highest -Force
        Start-ScheduledTask -TaskName LabTask
        $deadline = [DateTime]::UtcNow.AddMinutes($Minutes)
        do { Start-Sleep -Seconds 5 } while (((Get-ScheduledTask -TaskName LabTask).State -eq 'Running' -or !(Test-Path $out)) -and [DateTime]::UtcNow -lt $deadline)
        $result = if (Test-Path $out) { Get-Content $out -Raw } else { "TASK_ERROR: no output (last result $((Get-ScheduledTaskInfo -TaskName LabTask).LastTaskResult))" }
        Unregister-ScheduledTask -TaskName LabTask -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item "$dir\body.ps1", "$dir\wrapper.ps1", "$dir\task.json", $out -Force -ErrorAction SilentlyContinue
        $result
    } -Arguments @($ScriptText, $json, $Sec.admin, $netbios, $Minutes)
}
function Assert-Task([string]$Vm, [string]$Text) {
    $Text = $Text.Trim()
    if ($Text -notmatch 'TASK_OK') { throw "Task on $Vm failed: $Text" }
    ($Text -replace 'TASK_OK', '').Trim()
}

switch ($Phase) {
    HyperV {
        $f = Install-WindowsFeature Hyper-V, Hyper-V-PowerShell, RSAT-Clustering-PowerShell -IncludeManagementTools
        Write-Step "Hyper-V install: $($f.ExitCode); restart needed: $($f.RestartNeeded)"
        if ($f.RestartNeeded -eq 'Yes') { shutdown.exe /r /t 30 /f | Out-Null; Write-Step 'Restart scheduled in 30 s.' }
    }
    Network {
        if (!(Get-Volume -DriveLetter F -ErrorAction SilentlyContinue)) {
            $disk = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Sort-Object Size -Descending | Select-Object -First 1
            if (!$disk) { throw 'No raw data disk found.' }
            $disk | Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -UseMaximumSize -DriveLetter F |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel Lab -AllocationUnitSize 65536 -Confirm:$false | Out-Null
        }
        foreach ($d in $root, $mediaDir, $vmDir) { [void](New-Item -ItemType Directory -Force $d) }
        Set-VMHost -VirtualHardDiskPath $vmDir -VirtualMachinePath $vmDir
        if (!(Get-VMSwitch datacenter -ErrorAction SilentlyContinue)) { $null = New-VMSwitch -Name datacenter -SwitchType Internal }
        foreach ($s in 'storage-a','storage-b') { if (!(Get-VMSwitch $s -ErrorAction SilentlyContinue)) { $null = New-VMSwitch -Name $s -SwitchType Private } }
        $alias = 'vEthernet (datacenter)'
        if (!(Get-NetIPAddress -InterfaceAlias $alias -IPAddress "$net.1" -ErrorAction SilentlyContinue)) {
            $null = New-NetIPAddress -InterfaceAlias $alias -IPAddress "$net.1" -PrefixLength 24
        }
        if (!(Get-NetNat -Name labnat -ErrorAction SilentlyContinue)) { $null = New-NetNat -Name labnat -InternalIPInterfaceAddressPrefix "$net.0/24" }
        Get-VMSwitch | Select-Object Name, SwitchType | Format-Table -AutoSize
        Get-NetNat | Select-Object Name, InternalIPInterfaceAddressPrefix | Format-Table -AutoSize
        Get-Volume -DriveLetter F | Select-Object DriveLetter, FileSystemLabel, @{n='SizeGb';e={[int]($_.Size/1GB)}} | Format-Table -AutoSize
    }
    Media {
        [void](New-Item -ItemType Directory -Force $mediaDir, "$mediaDir\SQL2022")
        function Get-File([string]$Url, [string]$Path) {
            if (Test-Path $Path) { return }
            & curl.exe -sSL --retry 3 -o "$Path.part" $Url
            if ($LASTEXITCODE -ne 0) { throw "Download failed: $Url" }
            Move-Item "$Path.part" $Path -Force
        }
        Get-File 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US' "$mediaDir\WS2022.iso"
        Get-File 'https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-x64-ENU-Dev.iso' "$mediaDir\SQL2022\SQLServer2022-x64-ENU-Dev.iso"
        Get-File 'https://go.microsoft.com/fwlink/?linkid=2344711' "$mediaDir\SQL2025-SSEI-EntDev.exe"
        Get-File 'https://go.microsoft.com/fwlink/?LinkId=2116849' "$mediaDir\GatewayInstall.exe"
        Get-File 'https://aka.ms/AzureConnectedMachineAgent' "$mediaDir\AzureConnectedMachineAgent.msi"
        if (!(Get-ChildItem $mediaDir -Filter 'PowerShell-*-win-x64.zip')) {
            $rel = Invoke-RestMethod 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest' -Headers @{ 'User-Agent' = 'nested-lab' }
            $asset = $rel.assets | Where-Object name -like 'PowerShell-*-win-x64.zip' | Select-Object -First 1
            if (!$asset) { throw 'No PowerShell win-x64 zip in the latest release.' }
            Get-File $asset.browser_download_url "$mediaDir\$($asset.name)"
        }
        # SSEI hangs without a user profile (SYSTEM), so it runs as a scheduled task under the host administrator.
        $dir = "$mediaDir\SQL2025"
        if (!(Get-ChildItem $dir -Filter *.iso -ErrorAction SilentlyContinue)) {
            [void](New-Item -ItemType Directory -Force $dir)
            $action = New-ScheduledTaskAction -Execute "$mediaDir\SQL2025-SSEI-EntDev.exe" -Argument "/ACTION=Download /MEDIAPATH=$dir /MEDIATYPE=ISO /LANGUAGE=en-US /QUIET"
            $null = Register-ScheduledTask -TaskName SSEI -Action $action -User $Cfg.hostUser -Password $Sec.hostPassword -RunLevel Highest -Force
            Start-ScheduledTask -TaskName SSEI
            $deadline = [DateTime]::UtcNow.AddMinutes(40)
            do { Start-Sleep -Seconds 15 } while ((Get-ScheduledTask -TaskName SSEI).State -eq 'Running' -and [DateTime]::UtcNow -lt $deadline)
            $last = (Get-ScheduledTaskInfo -TaskName SSEI).LastTaskResult
            Stop-ScheduledTask -TaskName SSEI -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName SSEI -Confirm:$false
            Write-Step "SQL2025 SSEI result $last"
            if (!(Get-ChildItem $dir -Filter *.iso -ErrorAction SilentlyContinue)) { throw 'SQL2025 ISO download produced no ISO.' }
        }
        Get-ChildItem $mediaDir -Recurse -File | Select-Object FullName, @{n='MB';e={[int]($_.Length/1MB)}} | Format-Table -AutoSize
    }
    BaseImage {
        if (Test-Path $baseVhd) { Write-Step 'Base image exists.'; break }
        $iso = Mount-DiskImage -ImagePath "$mediaDir\WS2022.iso" -PassThru
        try {
            $letter = ($iso | Get-Volume).DriveLetter
            $wim = "${letter}:\sources\install.wim"
            $image = Get-WindowsImage -ImagePath $wim | Where-Object ImageName -like '*Datacenter*Desktop*' | Select-Object -First 1
            if (!$image) { throw 'Datacenter Desktop Experience image not found in install.wim.' }
            Write-Step "Applying $($image.ImageName) (index $($image.ImageIndex))."
            $tmp = "$vmDir\base-build.vhdx"
            Remove-Item $tmp -ErrorAction SilentlyContinue
            $null = New-VHD -Path $tmp -SizeBytes 127GB -Dynamic
            $disk = Mount-VHD $tmp -PassThru | Get-Disk
            try {
                Initialize-Disk -Number $disk.Number -PartitionStyle GPT
                Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false
                $esp = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
                $null = Format-Volume -Partition $esp -FileSystem FAT32 -NewFileSystemLabel System -Confirm:$false
                $null = New-Partition -DiskNumber $disk.Number -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
                $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
                $null = Format-Volume -Partition $os -FileSystem NTFS -NewFileSystemLabel Windows -Confirm:$false
                $esp | Add-PartitionAccessPath -AssignDriveLetter
                $s = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber).DriveLetter
                $w = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter
                $null = Expand-WindowsImage -ImagePath $wim -Index $image.ImageIndex -ApplyPath "${w}:\"
                # The image's own bcdboot: the host's newer bcdboot expects Secure Boot 2023 "EX" binaries that WS2022 media lacks.
                $o = cmd /c "${w}:\Windows\System32\bcdboot.exe ${w}:\Windows /s ${s}: /f UEFI 2>&1"
                if ($LASTEXITCODE -ne 0) { throw "bcdboot failed: $o" }
                Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber | Remove-PartitionAccessPath -AccessPath "${s}:\"
            } finally { Dismount-VHD $tmp }
            Move-Item $tmp $baseVhd
            Set-ItemProperty $baseVhd -Name IsReadOnly -Value $true
        } finally { Dismount-DiskImage -ImagePath "$mediaDir\WS2022.iso" | Out-Null }
        Get-Item $baseVhd | Select-Object FullName, @{n='MB';e={[int]($_.Length/1MB)}} | Format-Table -AutoSize
    }
    Guests {
        $only = if ($Cfg.only) { @($Cfg.only -split ',') } else { $guests.Name }
        foreach ($g in $guests | Where-Object Name -in $only) {
            if (Get-VM $g.Name -ErrorAction SilentlyContinue) { continue }
            $dir = "$vmDir\$($g.Name)"
            [void](New-Item -ItemType Directory -Force $dir)
            $os = "$dir\$($g.Name)-os.vhdx"
            $null = New-VHD -Path $os -ParentPath $baseVhd -Differencing
            $unattend = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>$($g.Name)</ComputerName>
      <TimeZone>UTC</TimeZone>
    </component>
    <component name="Microsoft-Windows-TerminalServices-LocalSessionManager" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <fDenyTSConnections>false</fDenyTSConnections>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <UserAccounts><AdministratorPassword><Value>$($Sec.admin)</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>
      <OOBE><HideEULAPage>true</HideEULAPage><SkipMachineOOBE>true</SkipMachineOOBE><SkipUserOOBE>true</SkipUserOOBE><ProtectYourPC>3</ProtectYourPC></OOBE>
    </component>
  </settings>
</unattend>
"@
            $mounted = Mount-VHD $os -Passthru | Get-Disk | Get-Partition | Where-Object { $_.Type -eq 'Basic' }
            try {
                $letter = $mounted.DriveLetter | Where-Object { $_ } | Select-Object -First 1
                if (!$letter) { $mounted | Add-PartitionAccessPath -AssignDriveLetter; $letter = (Get-Partition -DiskNumber $mounted.DiskNumber -PartitionNumber $mounted.PartitionNumber).DriveLetter }
                [void](New-Item -ItemType Directory -Force "${letter}:\Windows\Panther")
                Set-Content "${letter}:\Windows\Panther\unattend.xml" $unattend -Encoding UTF8
            } finally { Dismount-VHD $os }
            $vm = New-VM -Name $g.Name -Generation 2 -MemoryStartupBytes ($g.MemGb * 1GB) -VHDPath $os -SwitchName datacenter -Path $vmDir
            Set-VMMemory $vm -DynamicMemoryEnabled $false
            Set-VMProcessor $vm -Count $g.Cpu
            Set-VM $vm -AutomaticStartAction Start -AutomaticStopAction ShutDown -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
            Enable-VMIntegrationService -VMName $g.Name -Name 'Guest Service Interface'
            $i = 0
            foreach ($s in $g.Storage) { $i++; Add-VMNetworkAdapter -VMName $g.Name -SwitchName (@('storage-a','storage-b')[$i - 1]) -Name (@('storage-a','storage-b')[$i - 1]) }
            Get-VMNetworkAdapter -VMName $g.Name | Where-Object Name -eq 'Network Adapter' | Rename-VMNetworkAdapter -NewName datacenter
            if ($g.DataGb) {
                $data = "$dir\$($g.Name)-data.vhdx"
                $null = New-VHD -Path $data -SizeBytes ($g.DataGb * 1GB) -Dynamic
                Add-VMHardDiskDrive -VMName $g.Name -Path $data
            }
            for ($d = 0; $d -lt $g.Dvd; $d++) { Add-VMDvdDrive -VMName $g.Name }
            Start-VM $vm
            Write-Step "Started $($g.Name)."
        }
        foreach ($g in $guests | Where-Object Name -in $only) {
            Wait-Guest $g.Name $localAdmin 30
            $macs = Get-VMNetworkAdapter -VMName $g.Name | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Mac = ($_.MacAddress -replace '(..)(?!$)', '$1-') } }
            $ips = @{ datacenter = $g.Ip }
            for ($i = 0; $i -lt $g.Storage.Count; $i++) { $ips[@('storage-a','storage-b')[$i]] = $g.Storage[$i] }
            Invoke-Guest $g.Name {
                param($Macs, $Ips, $Gateway)
                foreach ($m in $Macs) {
                    $nic = Get-NetAdapter | Where-Object MacAddress -eq $m.Mac
                    if (!$nic) { throw "No adapter with MAC $($m.Mac)." }
                    if ($nic.Name -ne $m.Name) { Rename-NetAdapter -InputObject $nic -NewName $m.Name; $nic = Get-NetAdapter -Name $m.Name }
                    $ip = $Ips[$m.Name]
                    if (!(Get-NetIPAddress -InterfaceAlias $m.Name -IPAddress $ip -ErrorAction SilentlyContinue)) {
                        Set-NetIPInterface -InterfaceAlias $m.Name -Dhcp Disabled
                        Get-NetIPAddress -InterfaceAlias $m.Name -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
                        if ($m.Name -eq 'datacenter') {
                            $null = New-NetIPAddress -InterfaceAlias $m.Name -IPAddress $ip -PrefixLength 24 -DefaultGateway $Gateway
                        } else {
                            $null = New-NetIPAddress -InterfaceAlias $m.Name -IPAddress $ip -PrefixLength 24
                            Set-NetIPInterface -InterfaceAlias $m.Name -InterfaceMetric 50
                            Set-DnsClient -InterfaceAlias $m.Name -RegisterThisConnectionsAddress $false
                        }
                    }
                }
                Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses '192.168.50.10', '168.63.129.16'
                Enable-NetFirewallRule -Name FPS-ICMP4-ERQ-In -ErrorAction SilentlyContinue
                Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\ServerManager' -Name DoNotOpenServerManagerAtLogon -Value 1
                "$env:COMPUTERNAME " + ((Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -like '192.168.*').IPAddress -join ',')
            } -Arguments @($macs, $ips, "$net.1") -Credential $localAdmin
        }
        Get-VM | Select-Object Name, State, CPUUsage, @{n='MemGb';e={$_.MemoryAssigned/1GB}} | Format-Table -AutoSize
    }
    Domain {
        # PowerShell Direct falls back to the local SAM for an unknown domain, so DomainRole (5 = primary DC) is the reliable check.
        $role = try { Invoke-Guest DC01 { (Get-CimInstance Win32_ComputerSystem).DomainRole } -Credential $domainAdmin } catch { 0 }
        $pendingReboot = $role -lt 4 -and $(try { Invoke-Guest DC01 { Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\NTDS\Parameters' } -Credential $localAdmin } catch { $true })
        if ($role -lt 4) {
            if (!$pendingReboot) {
                Invoke-Guest DC01 {
                    param($Domain, $Netbios, $Pw)
                    $null = Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools
                    $null = Install-ADDSForest -DomainName $Domain -DomainNetbiosName $Netbios -InstallDns -NoRebootOnCompletion -Force `
                        -SafeModeAdministratorPassword (ConvertTo-SecureString $Pw -AsPlainText -Force) -WarningAction SilentlyContinue
                } -Arguments @($domain, $netbios, $Sec.admin) -Credential $localAdmin
            }
            Write-Step 'Forest created; restarting DC01.'
            Stop-VM DC01 -Force; Start-VM DC01
            Start-Sleep -Seconds 90
            Wait-Guest DC01 $domainAdmin 30
        }
        Invoke-Guest DC01 {
            param($Domain, $Netbios, $Accounts)
            $deadline = (Get-Date).AddMinutes(15)
            while ($true) { try { $null = Get-ADDomain -ErrorAction Stop; break } catch { if ((Get-Date) -gt $deadline) { throw }; Start-Sleep -Seconds 15 } }
            Set-DnsServerForwarder -IPAddress 168.63.129.16
            Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses 127.0.0.1
            foreach ($a in $Accounts) {
                if (!(Get-ADUser -Filter "SamAccountName -eq '$($a.Name)'")) {
                    New-ADUser -Name $a.Name -SamAccountName $a.Name -UserPrincipalName "$($a.Name)@$Domain" -Enabled $true `
                        -AccountPassword (ConvertTo-SecureString $a.Password -AsPlainText -Force) -PasswordNeverExpires $true -CannotChangePassword $true
                }
            }
            [void](New-Item C:\Witness -ItemType Directory -Force)
            if (!(Get-SmbShare -Name Witness -ErrorAction SilentlyContinue)) { $null = New-SmbShare -Name Witness -Path C:\Witness -FullAccess "$Netbios\Domain Admins" }
            "Domain $((Get-ADDomain).DNSRoot); users: " + ((Get-ADUser -Filter 'SamAccountName -like "svc-*"').SamAccountName -join ',')
        } -Arguments @($domain, $netbios, @(@{ Name = 'svc-sql22'; Password = $Sec.sql22 }, @{ Name = 'svc-sql25'; Password = $Sec.sql25 }))
        # Enterprise root CA: SQL Server certificates come from the domain PKI, as in most on-premises estates.
        $dn = ($domain -split '\.' | ForEach-Object { "DC=$_" }) -join ','
        Assert-Task DC01 (Invoke-GuestTask DC01 @'
param($Data)
if (!(Get-WindowsFeature ADCS-Cert-Authority).Installed) { $null = Install-WindowsFeature ADCS-Cert-Authority -IncludeManagementTools }
if (!(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -ErrorAction SilentlyContinue)) {
    $null = Install-AdcsCertificationAuthority -CAType EnterpriseRootCA -CACommonName $Data.ca -KeyLength 2048 -HashAlgorithmName SHA256 `
        -ValidityPeriod Years -ValidityPeriodUnits 5 -Force
}
$template = "CN=WebServer,CN=Certificate Templates,CN=Public Key Services,CN=Services,CN=Configuration,$($Data.dn)"
dsacls.exe $template /G "$($Data.netbios)\Domain Computers:CA;Enroll" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "dsacls failed with $LASTEXITCODE." }
"CA: " + (Get-Service CertSvc).Status
'@ @{ ca = "$netbios-CA"; dn = $dn; netbios = $netbios } 30)
    }
    Join {
        $members = $guests.Name | Where-Object { $_ -ne 'DC01' }
        $pending = @()
        foreach ($m in $members) {
            $state = Invoke-Guest $m {
                param($Domain, $Netbios, $Pw)
                Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses 192.168.50.10
                if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain) { return 'joined' }
                $c = [pscredential]::new("$Netbios\Administrator", (ConvertTo-SecureString $Pw -AsPlainText -Force))
                Add-Computer -DomainName $Domain -Credential $c -Force -WarningAction SilentlyContinue
                'joining'
            } -Arguments @($domain, $netbios, $Sec.admin) -Credential $localAdmin
            if ($state -eq 'joining') { $pending += $m; Invoke-Guest $m { shutdown.exe /r /t 3 /f | Out-Null } -Credential $localAdmin }
        }
        if ($pending) { Start-Sleep -Seconds 60 }
        foreach ($m in $members) {
            Wait-Guest $m $domainAdmin 20
            Invoke-Guest $m { "$env:COMPUTERNAME " + (Get-CimInstance Win32_ComputerSystem).Domain }
        }
    }
    San {
        $initiators = $guests | Where-Object Name -like 'SQLN*' | ForEach-Object { $_.Storage } | ForEach-Object { "IPAddress:$_" }
        Invoke-Guest SAN01 {
            param($Initiators)
            if (!(Get-WindowsFeature FS-iSCSITarget-Server).Installed) { $null = Install-WindowsFeature FS-iSCSITarget-Server -IncludeManagementTools }
            if (!(Get-Volume -DriveLetter E -ErrorAction SilentlyContinue)) {
                Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Select-Object -First 1 | Initialize-Disk -PartitionStyle GPT -PassThru |
                    New-Partition -UseMaximumSize -DriveLetter E | Format-Volume -FileSystem NTFS -NewFileSystemLabel SAN -AllocationUnitSize 65536 -Confirm:$false | Out-Null
            }
            [void](New-Item E:\iSCSI -ItemType Directory -Force)
            if (!(Get-IscsiServerTarget -TargetName fci -ErrorAction SilentlyContinue)) { $null = New-IscsiServerTarget -TargetName fci -InitiatorIds $Initiators }
            foreach ($l in @(@('fci22-data', 64), @('fci22-log', 32), @('fci25-data', 65), @('fci25-log', 33))) {
                $p = "E:\iSCSI\$($l[0]).vhdx"
                if (!(Test-Path $p)) { $null = New-IscsiVirtualDisk -Path $p -SizeBytes ([int64]$l[1] * 1GB) }
                if (!((Get-IscsiServerTarget -TargetName fci).LunMappings | Where-Object Path -eq $p)) { Add-IscsiVirtualDiskTargetMapping -TargetName fci -Path $p }
            }
            $t = Get-IscsiServerTarget -TargetName fci
            "Target $($t.TargetIqn): $($t.LunMappings.Count) LUNs; initiators $($t.InitiatorIds.Value -join ',')"
        } -Arguments @(, [string[]]$initiators)
        $sanPortals = @('192.168.51.20', '192.168.52.20')
        foreach ($g in $guests | Where-Object Name -like 'SQLN*') {
            $n = $g.Name
            $restart = Invoke-Guest $n {
                $r = Install-WindowsFeature Failover-Clustering, Multipath-IO -IncludeManagementTools
                Set-Service MSiSCSI -StartupType Automatic
                Start-Service MSiSCSI
                [string]$r.RestartNeeded
            }
            if ($restart -eq 'Yes') { Write-Step "$n restarting after feature install."; Restart-Guest $n }
            $claimed = Invoke-Guest $n {
                # The MPIO WMI provider can lag a few seconds behind PowerShell Direct after a reboot.
                for ($i = 0; ; $i++) { try { return [bool](Get-MSDSMAutomaticClaimSettings -ErrorAction Stop)['iSCSI'] } catch { if ($i -ge 12) { throw }; Start-Sleep 10 } }
            }
            if (!$claimed) {
                Invoke-Guest $n { Enable-MSDSMAutomaticClaim -BusType iSCSI; Set-MSDSMGlobalDefaultLoadBalancePolicy -Policy RR }
                Write-Step "$n restarting after MPIO claim."
                Restart-Guest $n
            }
            Invoke-Guest $n {
                param($Mine, $San)
                for ($i = 0; $i -lt 2; $i++) {
                    if (!(Get-IscsiTargetPortal | Where-Object TargetPortalAddress -eq $San[$i])) {
                        $null = New-IscsiTargetPortal -TargetPortalAddress $San[$i] -InitiatorPortalAddress $Mine[$i]
                    }
                }
                $target = Get-IscsiTarget | Select-Object -First 1
                for ($i = 0; $i -lt 2; $i++) {
                    if (!(Get-IscsiConnection -ErrorAction SilentlyContinue | Where-Object TargetAddress -eq $San[$i])) {
                        $null = Connect-IscsiTarget -NodeAddress $target.NodeAddress -TargetPortalAddress $San[$i] -InitiatorPortalAddress $Mine[$i] `
                            -IsMultipathEnabled $true -IsPersistent $true
                    }
                }
                Start-Sleep -Seconds 5
                "$env:COMPUTERNAME sessions=$(@(Get-IscsiSession).Count) iscsiDisks=$(@(Get-Disk | Where-Object BusType -eq 'iSCSI').Count)"
            } -Arguments @($g.Storage, $sanPortals)
        }
        Invoke-Guest SQLN1 {
            $map = @{ 64 = @('G', 'FCI22-DATA'); 32 = @('H', 'FCI22-LOG'); 65 = @('I', 'FCI25-DATA'); 33 = @('J', 'FCI25-LOG') }
            $disks = @(Get-Disk | Where-Object BusType -eq 'iSCSI')
            if ($disks.Count -ne 4) { throw "Expected 4 iSCSI disks with MPIO, found $($disks.Count)." }
            foreach ($d in $disks) {
                $m = $map[[int]($d.Size / 1GB)]
                if (!$m) { throw "Unexpected LUN size $($d.Size)." }
                if ($d.PartitionStyle -ne 'RAW') { continue }
                if ($d.IsOffline) { Set-Disk -Number $d.Number -IsOffline $false }
                Set-Disk -Number $d.Number -IsReadOnly $false
                Initialize-Disk -Number $d.Number -PartitionStyle GPT
                New-Partition -DiskNumber $d.Number -UseMaximumSize -DriveLetter $m[0] |
                    Format-Volume -FileSystem NTFS -NewFileSystemLabel $m[1] -AllocationUnitSize 65536 -Confirm:$false | Out-Null
            }
            Get-Volume | Where-Object FileSystemLabel -like 'FCI*' | Sort-Object DriveLetter |
                Select-Object DriveLetter, FileSystemLabel, @{n='Gb';e={[int]($_.Size/1GB)}} | Format-Table -AutoSize | Out-String
            (mpclaim.exe -s -d | Out-String).Trim()
        }
    }
    Cluster {
        Assert-Task SQLN1 (Invoke-GuestTask SQLN1 @'
param($Data)
Import-Module FailoverClusters
$cluster = try { Get-Cluster -Name $Data.name -ErrorAction Stop } catch { $null }
if (!$cluster) {
    $report = Test-Cluster -Node $Data.nodes -Include 'Inventory', 'Network', 'System Configuration', 'Storage' -ReportName C:\Lab\cluster-validation -WarningAction SilentlyContinue
    "Validation report: $($report.FullName)"
    $null = New-Cluster -Name $Data.name -Node $Data.nodes -StaticAddress $Data.ip -NoStorage -WarningAction SilentlyContinue
}
foreach ($n in Get-ClusterNetwork) {
    switch ($n.Address) {
        '192.168.50.0' { if ($n.Name -ne 'datacenter') { $n.Name = 'datacenter' }; $n.Role = 3 }
        '192.168.51.0' { if ($n.Name -ne 'storage-a') { $n.Name = 'storage-a' }; $n.Role = 0 }
        '192.168.52.0' { if ($n.Name -ne 'storage-b') { $n.Name = 'storage-b' }; $n.Role = 0 }
    }
}
$null = Get-ClusterAvailableDisk | Add-ClusterDisk
foreach ($r in Get-ClusterResource | Where-Object ResourceType -eq 'Physical Disk') {
    $label = (Get-CimInstance -Namespace root/MSCluster -ClassName MSCluster_Resource -Filter "Name='$($r.Name)'" |
        Get-CimAssociatedInstance -ResultClassName MSCluster_Disk | Get-CimAssociatedInstance -ResultClassName MSCluster_DiskPartition).VolumeLabel
    if (!$label) { throw "No volume label for $($r.Name)." }
    if ($r.Name -ne $label) { $r.Name = $label }
}
Get-ClusterNetwork | Select-Object Name, Address, Role | Format-Table -AutoSize | Out-String
'@ @{ name = 'SQLCLU'; nodes = @('SQLN1', 'SQLN2'); ip = "$net.40" } 40)
        Invoke-Guest DC01 {
            param($Netbios)
            $acct = "$Netbios\SQLCLU$"
            $null = Grant-SmbShareAccess -Name Witness -AccountName $acct -AccessRight Full -Force
            $null = icacls C:\Witness /grant "${acct}:(OI)(CI)F"
        } -Arguments @($netbios)
        Assert-Task SQLN1 (Invoke-GuestTask SQLN1 @'
param($Data)
$null = Set-ClusterQuorum -FileShareWitness $Data.witness
(Get-ClusterQuorum | Select-Object Cluster, QuorumResource | Format-List | Out-String).Trim()
Get-ClusterResource | Select-Object Name, ResourceType, State, OwnerNode | Format-Table -AutoSize | Out-String
'@ @{ witness = '\\DC01\Witness' } 10)
    }
    Sql {
        $i = $instances | Where-Object Key -eq $Cfg.instance
        if (!$i) { throw "Unknown instance key $($Cfg.instance)." }
        $iso = Get-ChildItem "$mediaDir\$($i.Iso)" -Filter *.iso | Select-Object -First 1
        foreach ($n in 'SQLN1', 'SQLN2') {
            $dvd = @(Get-VMDvdDrive -VMName $n | Sort-Object ControllerLocation)[$instances.IndexOf($i)]
            if ($dvd.Path -ne $iso.FullName) { Set-VMDvdDrive -VMName $n -ControllerNumber $dvd.ControllerNumber -ControllerLocation $dvd.ControllerLocation -Path $iso.FullName }
        }
        $account = "$netbios\$($i.Account)"
        $password = if ($i.Key -eq '22') { $Sec.sql22 } else { $Sec.sql25 }
        $body = @'
param($Data)
$setup = Get-Volume | Where-Object DriveType -eq 'CD-ROM' | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter):\setup.exe" } |
    Where-Object { (Test-Path $_) -and (Get-Item $_).VersionInfo.ProductMajorPart -eq $Data.major } | Select-Object -First 1
if (!$setup) { throw "No SQL Server $($Data.major) setup media mounted." }
$p = Start-Process -FilePath $setup -ArgumentList $Data.arguments -Wait -PassThru -NoNewWindow
$summary = Get-ChildItem "C:\Program Files\Microsoft SQL Server\$($Data.major)0\Setup Bootstrap\Log\Summary.txt" -ErrorAction SilentlyContinue
if ($p.ExitCode -notin 0, 3010) {
    $lines = if ($summary) { (Get-Content $summary.FullName | Where-Object { $_ -match 'Exit code|Exit message|Exit facility|Requested action|Failure|Status' } | Select-Object -First 20) -join ' | ' }
    throw "Setup $($Data.action) exit $($p.ExitCode): $lines"
}
"Setup $($Data.action) on $env:COMPUTERNAME exit $($p.ExitCode)"
'@
        $installed = Invoke-Guest SQLN1 { param($g) [bool](Get-ClusterGroup -Name $g -ErrorAction SilentlyContinue) } -Arguments @("SQL Server ($($i.Instance))")
        if (!$installed) {
            $arguments = @(
                '/Q', '/ACTION=InstallFailoverCluster', '/IACCEPTSQLSERVERLICENSETERMS', '/UpdateEnabled=False', '/FEATURES=SQLENGINE'
                "/INSTANCENAME=$($i.Instance)", "/INSTANCEID=$($i.Instance)", "/FAILOVERCLUSTERNETWORKNAME=$($i.Network)"
                "/FAILOVERCLUSTERGROUP=`"SQL Server ($($i.Instance))`"", "/FAILOVERCLUSTERIPADDRESSES=`"IPv4;$($i.Ip);datacenter;255.255.255.0`""
                "/FAILOVERCLUSTERDISKS=`"FCI$($i.Key)-DATA`" `"FCI$($i.Key)-LOG`"", "/INSTALLSQLDATADIR=$($i.Data):\"
                "/SQLUSERDBDIR=$($i.Data):\Data", "/SQLUSERDBLOGDIR=$($i.Log):\Log", "/SQLTEMPDBDIR=$($i.Data):\TempDB", "/SQLTEMPDBLOGDIR=$($i.Log):\TempDBLog"
                "/SQLSVCACCOUNT=$account", "/SQLSVCPASSWORD=$password", "/AGTSVCACCOUNT=$account", "/AGTSVCPASSWORD=$password"
                "/SQLSYSADMINACCOUNTS=`"$netbios\Domain Admins`"", '/SECURITYMODE=SQL', "/SAPWD=$($Sec.sa)", '/SQLSVCINSTANTFILEINIT=True'
            ) -join ' '
            Write-Output (Assert-Task SQLN1 (Invoke-GuestTask SQLN1 $body @{ major = $i.Major; action = 'InstallFailoverCluster'; arguments = $arguments } 90))
        }
        $added = Invoke-Guest SQLN2 { param($n) [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -Name $n -ErrorAction SilentlyContinue) } -Arguments @($i.Instance)
        if (!$added) {
            $arguments = @(
                '/Q', '/ACTION=AddNode', '/IACCEPTSQLSERVERLICENSETERMS', '/UpdateEnabled=False', "/INSTANCENAME=$($i.Instance)"
                "/FAILOVERCLUSTERIPADDRESSES=`"IPv4;$($i.Ip);datacenter;255.255.255.0`"", '/CONFIRMIPDEPENDENCYCHANGE=0'
                "/SQLSVCACCOUNT=$account", "/SQLSVCPASSWORD=$password", "/AGTSVCACCOUNT=$account", "/AGTSVCPASSWORD=$password"
            ) -join ' '
            Write-Output (Assert-Task SQLN2 (Invoke-GuestTask SQLN2 $body @{ major = $i.Major; action = 'AddNode'; arguments = $arguments } 90))
        }
        Invoke-Guest SQLN1 { param($g) Get-ClusterGroup -Name $g | Get-ClusterOwnerNode | Out-String; Get-ClusterGroup -Name $g | Get-ClusterResource | Select-Object Name, State, OwnerNode | Format-Table -AutoSize | Out-String } -Arguments @("SQL Server ($($i.Instance))")
    }
    Configure {
        # Static port, firewall, SQL Browser on and a domain PKI certificate for each FCI network name.
        $caCert = Invoke-Guest DC01 { param($Ca) $c = Get-ChildItem Cert:\LocalMachine\Root | Where-Object Subject -like "CN=$Ca,*" | Select-Object -First 1; if (!$c) { throw "Root certificate $Ca not found." }; [Convert]::ToBase64String($c.RawData) } -Arguments @("$netbios-CA")
        foreach ($m in $guests.Name | Where-Object { $_ -ne 'DC01' }) {
            Invoke-Guest $m {
                param($Ca)
                $p = "$env:TEMP\onprem-ca.cer"
                [IO.File]::WriteAllBytes($p, [Convert]::FromBase64String($Ca))
                $null = Import-Certificate -FilePath $p -CertStoreLocation Cert:\LocalMachine\Root
            } -Arguments @($caCert)
        }
        foreach ($i in $instances) {
            $fqdn = "$($i.Network).$domain"
            $key = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL$($i.Major).$($i.Instance)\MSSQLServer\SuperSocketNetLib"
            $out = Assert-Task SQLN1 (Invoke-GuestTask SQLN1 @'
param($Data)
$existing = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$($Data.fqdn)" -and $_.NotAfter -gt (Get-Date).AddDays(30) } | Select-Object -First 1
if (!$existing) {
    $dir = 'C:\Lab\Cert'
    [void](New-Item $dir -ItemType Directory -Force)
    $inf = @"
[Version]
Signature="`$Windows NT`$"
[NewRequest]
Subject = "CN=$($Data.fqdn)"
Exportable = TRUE
KeyLength = 2048
KeySpec = 1
KeyUsage = 0xA0
MachineKeySet = TRUE
ProviderName = "Microsoft RSA SChannel Cryptographic Provider"
ProviderType = 12
RequestType = PKCS10
[EnhancedKeyUsageExtension]
OID=1.3.6.1.5.5.7.3.1
[Extensions]
2.5.29.17 = "{text}"
_continue_ = "dns=$($Data.fqdn)&"
_continue_ = "dns=$($Data.short)&"
[RequestAttributes]
CertificateTemplate = WebServer
"@
    Set-Content "$dir\$($Data.short).inf" $inf -Encoding ASCII
    Remove-Item "$dir\$($Data.short).req", "$dir\$($Data.short).cer", "$dir\$($Data.short).rsp" -ErrorAction SilentlyContinue
    certreq.exe -new -q "$dir\$($Data.short).inf" "$dir\$($Data.short).req" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "certreq -new failed ($LASTEXITCODE)." }
    $submit = certreq.exe -submit -q -config $Data.ca "$dir\$($Data.short).req" "$dir\$($Data.short).cer" | Out-String
    if ($LASTEXITCODE -ne 0) { throw "certreq -submit failed: $submit" }
    certreq.exe -accept -q "$dir\$($Data.short).cer" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "certreq -accept failed ($LASTEXITCODE)." }
    $existing = Get-ChildItem Cert:\LocalMachine\My | Where-Object Subject -eq "CN=$($Data.fqdn)" | Sort-Object NotAfter -Descending | Select-Object -First 1
}
$pfx = "C:\Lab\Cert\$($Data.short).pfx"
$null = Export-PfxCertificate -Cert $existing -FilePath $pfx -Password (ConvertTo-SecureString $Data.pfxPassword -AsPlainText -Force)
"THUMB=$($existing.Thumbprint)"
"PFX=" + [Convert]::ToBase64String([IO.File]::ReadAllBytes($pfx)) + '#END'
Remove-Item $pfx -Force
'@ @{ fqdn = $fqdn; short = $i.Network; ca = "DC01.$domain\$netbios-CA"; pfxPassword = $Sec.admin } 15)
            # Task output is width-wrapped, so whitespace is removed before parsing.
            $flat = $out -replace '\s', ''
            $thumb = ([regex]::Match($flat, 'THUMB=([0-9A-F]{40})')).Groups[1].Value
            $pfx = ([regex]::Match($flat, 'PFX=([A-Za-z0-9+/=]+)#END')).Groups[1].Value
            if (!$thumb -or !$pfx) { throw "Certificate for $fqdn not issued: $out" }
            foreach ($n in 'SQLN1', 'SQLN2') {
                Invoke-Guest $n {
                    param($Pfx, $Pw, $Thumb, $Account, $Port, $Key)
                    if (!(Test-Path "Cert:\LocalMachine\My\$Thumb")) {
                        $p = "$env:TEMP\sql.pfx"
                        [IO.File]::WriteAllBytes($p, [Convert]::FromBase64String($Pfx))
                        $null = Import-PfxCertificate -FilePath $p -CertStoreLocation Cert:\LocalMachine\My -Password (ConvertTo-SecureString $Pw -AsPlainText -Force)
                        Remove-Item $p -Force
                    }
                    $c = Get-Item "Cert:\LocalMachine\My\$Thumb"
                    $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($c)
                    $unique = if ($rsa -is [System.Security.Cryptography.RSACng]) { $rsa.Key.UniqueName } else { $rsa.CspKeyContainerInfo.UniqueKeyContainerName }
                    $keyFile = "$env:ProgramData\Microsoft\Crypto\Keys\$unique", "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys\$unique" | Where-Object { Test-Path $_ } | Select-Object -First 1
                    if (!$keyFile) { throw "Private key file $unique not found for $Thumb." }
                    $null = icacls $keyFile /grant "${Account}:R"
                    if (!(Get-NetFirewallRule -Name "SQL-$Port" -ErrorAction SilentlyContinue)) {
                        $null = New-NetFirewallRule -Name "SQL-$Port" -DisplayName "SQL Server FCI TCP $Port" -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow
                    }
                    if (Test-Path $Key) {
                        Set-ItemProperty "$Key\Tcp\IPAll" -Name TcpPort -Value "$Port"
                        Set-ItemProperty "$Key\Tcp\IPAll" -Name TcpDynamicPorts -Value ''
                        Set-ItemProperty $Key -Name Certificate -Value $Thumb.ToLowerInvariant()
                    }
                    # The FCI resource DLL connects to <network name>\<instance>, so SQL Browser must resolve the fixed port.
                    Get-Service SQLBrowser -ErrorAction SilentlyContinue | ForEach-Object { Set-Service $_.Name -StartupType Automatic; Start-Service $_.Name }
                } -Arguments @($pfx, $Sec.admin, $thumb, "$netbios\$($i.Account)", $i.Port, $key)
            }
            Invoke-Guest SQLN1 {
                param($Group)
                $g = Get-ClusterGroup -Name $Group
                $null = Stop-ClusterGroup -InputObject $g -Wait 120
                $null = Start-ClusterGroup -InputObject $g -Wait 180
                "$Group " + (Get-ClusterGroup -Name $Group).State + ' on ' + (Get-ClusterGroup -Name $Group).OwnerNode
            } -Arguments @("SQL Server ($($i.Instance))")
        }
    }
    Initialize {
        foreach ($i in $instances | Where-Object { !$Cfg.instance -or $_.Key -eq $Cfg.instance }) {
            $grant = if ($i.Key -eq '22') {
                "GRANT CONNECT, SELECT TO [$($Cfg.mirrorLogin)]; IF IS_ROLEMEMBER(N'OrdersCdcReaders', N'$($Cfg.mirrorLogin)') <> 1 ALTER ROLE OrdersCdcReaders ADD MEMBER [$($Cfg.mirrorLogin)];"
            } else {
                "GRANT CONNECT, SELECT, ALTER ANY EXTERNAL MIRROR, VIEW DATABASE PERFORMANCE STATE, VIEW DATABASE SECURITY STATE TO [$($Cfg.mirrorLogin)];"
            }
            Write-Output (Assert-Task SQLN1 (Invoke-GuestTask SQLN1 @'
param($Data)
$sql = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$($Data.server);Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=False")
try {
    $sql.Open()
    function Invoke-Batch([string]$Text, [hashtable]$Parameters = @{}) {
        $cmd = $sql.CreateCommand()
        try {
            $cmd.CommandText = $Text
            $cmd.CommandTimeout = 300
            foreach ($k in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Parameters[$k]) }
            [void]$cmd.ExecuteNonQuery()
        } finally { $cmd.Dispose() }
    }
    foreach ($batch in ($Data.source -split '(?im)^\s*GO\s*$')) { if ($batch.Trim()) { Invoke-Batch $batch } }
    Invoke-Batch @"
USE FciMirrorLab;
DECLARE @Quoted nvarchar(258) = QUOTENAME(@Password, '''');
DECLARE @Name nvarchar(258) = QUOTENAME(@LoginName);
DECLARE @Sql nvarchar(max);
SET @Sql = CASE WHEN SUSER_ID(@LoginName) IS NULL
    THEN N'CREATE LOGIN ' + @Name + N' WITH PASSWORD = ' + @Quoted + N', CHECK_POLICY = ON'
    ELSE N'ALTER LOGIN ' + @Name + N' WITH PASSWORD = ' + @Quoted END;
EXEC (@Sql);
IF USER_ID(@LoginName) IS NULL BEGIN SET @Sql = N'CREATE USER ' + @Name + N' FOR LOGIN ' + @Name; EXEC (@Sql); END;
$($Data.grant)
"@ @{ '@Password' = $Data.password; '@LoginName' = $Data.login }
    $cmd = $sql.CreateCommand()
    $cmd.CommandText = "SELECT CONCAT(@@SERVERNAME, ' ', CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')), ' ', CONVERT(nvarchar(128), SERVERPROPERTY('Edition')), ' node=', CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS')), ' encrypt=', (SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID), ' port=', (SELECT local_tcp_port FROM sys.dm_exec_connections WHERE session_id = @@SPID))"
    $cmd.ExecuteScalar()
} finally { $sql.Dispose() }
'@ @{ server = "$($i.Network).$domain,$($i.Port)"; source = $Cfg.files."source$($i.Key)"; grant = $grant; password = $Sec.mirror; login = $Cfg.mirrorLogin } 15))
        }
    }
    Arc {
        # Connects SQL nodes to Azure Arc. Azure IMDS is blocked in each guest, because NAT through the Azure
        # host would otherwise expose the host's IMDS and the agent would refuse to onboard an "Azure VM".
        $targets = if ($Cfg.only) { @($Cfg.only -split ',') } else { @('SQLN1', 'SQLN2') }
        foreach ($n in $targets) {
            Copy-VMFile -Name $n -SourcePath "$mediaDir\AzureConnectedMachineAgent.msi" -DestinationPath 'C:\Lab\Media\AzureConnectedMachineAgent.msi' -CreateFullPath -FileSource Host -Force
            Invoke-Guest $n {
                param($Token, $Sub, $Rg, $Tenant, $Location)
                if (!(Get-NetFirewallRule -Name BlockAzureImds -ErrorAction SilentlyContinue)) {
                    $null = New-NetFirewallRule -Name BlockAzureImds -DisplayName 'Block Azure IMDS (nested lab)' -Direction Outbound -RemoteAddress 169.254.169.254, 169.254.169.253 -Action Block
                }
                $agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
                if (!(Test-Path $agent)) {
                    $p = Start-Process msiexec.exe -ArgumentList '/i C:\Lab\Media\AzureConnectedMachineAgent.msi /qn /l*v C:\Lab\arc-install.log' -Wait -PassThru
                    if ($p.ExitCode -notin 0, 3010) { throw "Arc agent install exit $($p.ExitCode)." }
                }
                $show = & $agent show --json | ConvertFrom-Json
                if ($show.status -ne 'Connected') {
                    $out = & $agent connect --access-token $Token --subscription-id $Sub --resource-group $Rg --tenant-id $Tenant --location $Location `
                        --resource-name $env:COMPUTERNAME --cloud AzureCloud --tags 'lab=nested-fci' 2>&1 | Out-String
                    if ($LASTEXITCODE -ne 0) { throw "azcmagent connect failed: $($out.Substring([Math]::Max(0, $out.Length - 1200)))" }
                    $show = & $agent show --json | ConvertFrom-Json
                }
                "$env:COMPUTERNAME arc=$($show.status) agent=$($show.agentVersion) resource=$($show.resourceName)"
            } -Arguments @($Sec.armToken, $Cfg.subscription, $Cfg.resourceGroup, $Cfg.tenant, $Cfg.location)
        }
    }
    Gateway {
        # On-premises data gateway cluster: GW01 creates it, GW02 joins as a member. Registration uses the
        # DataGateway module (PowerShell 7) with a service principal, so no interactive sign-in is needed.
        $zip = Get-ChildItem $mediaDir -Filter 'PowerShell-*-win-x64.zip' | Select-Object -First 1
        $inner = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
$d = Get-Content -Raw 'C:\Lab\Task\inner.json' | ConvertFrom-Json
Remove-Item 'C:\Lab\Task\inner.json' -Force
function Install-GalleryModule([string]$Name) {
    # Direct nupkg download: Install-PSResource returned "Not Found" for these packages in the guest.
    $dest = "C:\Program Files\PowerShell\Modules\$Name"
    if (!(Test-Path "$dest\*.nuspec")) {
        $nupkg = "C:\Lab\Media\$Name.zip"
        Invoke-WebRequest "https://www.powershellgallery.com/api/v2/package/$Name" -OutFile $nupkg -UseBasicParsing
        Expand-Archive $nupkg $dest -Force
        Remove-Item "$dest\_rels", "$dest\package", "$dest\[[]Content_Types[]].xml" -Recurse -Force -ErrorAction SilentlyContinue
    }
    $deps = ([xml](Get-Content (Get-ChildItem $dest -Filter *.nuspec).FullName)).package.metadata.dependencies.dependency.id
    foreach ($m in $deps) { Install-GalleryModule $m }
}
Install-GalleryModule DataGateway
Import-Module DataGateway
$null = Connect-DataGatewayServiceAccount -ApplicationId $d.appId -ClientSecret (ConvertTo-SecureString $d.secret -AsPlainText -Force) -Tenant $d.tenant
if (!(Get-Service PBIEgwService -ErrorAction SilentlyContinue)) { Install-DataGateway -AcceptConditions -InstallerLocation $d.installer | Out-Null }
$rk = ConvertTo-SecureString $d.recoveryKey -AsPlainText -Force
$cluster = Get-DataGatewayCluster | Where-Object Name -eq $d.cluster | Select-Object -First 1
if ($d.primary) {
    if (!$cluster) {
        $null = Add-DataGatewayCluster -RecoveryKey $rk -GatewayName $d.cluster -OverwriteExistingGateway
        $cluster = Get-DataGatewayCluster | Where-Object Name -eq $d.cluster | Select-Object -First 1
    }
} else {
    if (!$cluster) { throw "Gateway cluster $($d.cluster) not found." }
    $members = (Get-DataGatewayCluster -GatewayClusterId $cluster.Id).MemberGateways
    if (!($members | Where-Object Name -eq $env:COMPUTERNAME)) {
        $null = Add-DataGatewayClusterMember -RecoveryKey $rk -GatewayName $env:COMPUTERNAME -GatewayClusterId $cluster.Id -OverwriteExistingGateway
    }
}
if (!$cluster) { throw 'Gateway cluster was not created.' }
try { $null = Add-DataGatewayClusterUser -GatewayClusterId $cluster.Id -PrincipalObjectId $d.adminId -AllowedDataSourceTypes $null -Role Admin } catch { "Admin grant: $($_.Exception.Message)" }
"CLUSTER=$($cluster.Id)"
(Get-DataGatewayCluster -GatewayClusterId $cluster.Id).MemberGateways | Select-Object Name, Version, Status, Id | Format-Table -AutoSize | Out-String -Width 200
} catch { 'INNER_ERROR: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage }
'@
        $body = @'
param($Data)
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
if (!(Test-Path $pwsh)) { Expand-Archive $Data.zip 'C:\Program Files\PowerShell\7' -Force }
Set-Content 'C:\Lab\Task\inner.ps1' $Data.inner -Encoding UTF8
$Data.PSObject.Properties.Remove('inner')
$Data | ConvertTo-Json -Compress | Set-Content 'C:\Lab\Task\inner.json' -Encoding UTF8
try { $out = (cmd /c "`"$pwsh`" -NoProfile -ExecutionPolicy Bypass -File C:\Lab\Task\inner.ps1 2>&1") -join "`n" } finally { Remove-Item 'C:\Lab\Task\inner.ps1', 'C:\Lab\Task\inner.json' -Force -ErrorAction SilentlyContinue }
if ($out -match 'INNER_ERROR') { throw $out }
$out
'@
        $targets = if ($Cfg.only) { @($Cfg.only -split ',') } else { @('GW01', 'GW02') }
        foreach ($gw in $targets) {
            foreach ($f in $zip.FullName, "$mediaDir\GatewayInstall.exe") {
                Copy-VMFile -Name $gw -SourcePath $f -DestinationPath "C:\Lab\Media\$(Split-Path $f -Leaf)" -CreateFullPath -FileSource Host -Force
            }
            Write-Output (Assert-Task $gw (Invoke-GuestTask $gw $body @{
                inner = $inner; zip = "C:\Lab\Media\$($zip.Name)"; installer = 'C:\Lab\Media\GatewayInstall.exe'; primary = ($gw -eq 'GW01')
                cluster = $Cfg.gatewayCluster; appId = $Cfg.gatewayAppId; tenant = $Cfg.tenant; adminId = $Cfg.adminObjectId
                secret = $Sec.gatewaySecret; recoveryKey = $Sec.recoveryKey
            } 45))
        }
    }
    Workload {
        # Synthetic transactions from DC01 through the FCI network names; see NestedWorkload.ps1.
        $servers = foreach ($k in @($Cfg.instance -split ',')) { $i = $instances | Where-Object Key -eq $k; "$($i.Network).$domain,$($i.Port)" }
        Assert-Task DC01 (Invoke-GuestTask DC01 $Cfg.files.NestedWorkload @{ servers = @($servers); seconds = [int]$Cfg.seconds; rate = [double]$Cfg.rate } ([int]($Cfg.seconds / 60) + 20))
    }
    Parity {
        # Source aggregates through each network name, comparable with the Fabric side of Watch-FciNativeMirror.ps1.
        $servers = foreach ($k in @($Cfg.instance -split ',')) { $i = $instances | Where-Object Key -eq $k; "$($i.Network).$domain,$($i.Port)" }
        Assert-Task DC01 (Invoke-GuestTask DC01 @'
param($Data)
foreach ($s in @($Data.servers)) {
    $c = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$s;Database=FciMirrorLab;Integrated Security=True;Encrypt=True")
    try {
        $c.Open(); $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 300
        $cmd.CommandText = "SELECT CONVERT(sysname, SERVERPROPERTY('ComputerNamePhysicalNetBIOS')), (SELECT COUNT(*) FROM dbo.Orders), (SELECT SUM(CONVERT(bigint, OrderId)) FROM dbo.Orders), (SELECT SUM(Amount) FROM dbo.Orders), (SELECT COUNT(*) FROM dbo.LoadEvents), (SELECT MAX(EventId) FROM dbo.LoadEvents)"
        $r = $cmd.ExecuteReader(); [void]$r.Read()
        "$s node=$($r[0]) Orders=$($r[1]);OrderIdSum=$($r[2]);AmountSum=$($r[3]);LoadEvents=$($r[4]);MaxEventId=$($r[5])"
    } finally { $c.Dispose() }
}
'@ @{ servers = @($servers) } 15)
    }
    Fault {
        # Fault injection from the Hyper-V host while the workload runs. Steps (comma-separated):
        # wait:<s> | move:<node> | crash:<s> (power off the owner of SQL22) | nicoff:<s> (owner's datacenter NIC)
        # storageoff:<a|b>:<s> (owner's storage NIC) | sanreset:<s> (power off the iSCSI target) | gwstop:<vm[+vm]>:<s>
        $groups = 'SQL Server (INST22)', 'SQL Server (INST25)'
        function Get-Owners {
            foreach ($n in 'SQLN1', 'SQLN2') {
                if ((Get-VM $n).State -ne 'Running') { continue }
                try { return (Invoke-Guest $n { param($g) Get-ClusterGroup -Name $g | ForEach-Object { "$($_.Name -replace 'SQL Server \((.+)\)','$1')=$($_.OwnerNode)/$($_.State)" } } -Arguments @(, $groups)) -join ' ' } catch { }
            }
            'owners=unknown'
        }
        function Get-Owner22 { if ((Get-Owners) -match 'INST22=(SQLN\d)') { $Matches[1] } else { throw 'INST22 owner unknown' } }
        Write-Step "start $(Get-Owners)"
        foreach ($step in @($Cfg.steps -split ',')) {
            $a = $step.Trim().Split(':')
            switch ($a[0]) {
                'wait' { Start-Sleep -Seconds ([int]$a[1]) }
                'move' { Invoke-Guest $a[1] { param($g, $n) foreach ($x in $g) { Move-ClusterGroup -Name $x -Node $n | Out-Null } } -Arguments @($groups, $a[1]) }
                'crash' { $o = Get-Owner22; Write-Step "power off $o"; Stop-VM $o -TurnOff -Force; Start-Sleep ([int]$a[1]); Start-VM $o; Write-Step "power on $o" }
                'nicoff' { $o = Get-Owner22; Write-Step "disconnect $o datacenter"; Disconnect-VMNetworkAdapter -VMName $o -Name datacenter; Start-Sleep ([int]$a[1]); Connect-VMNetworkAdapter -VMName $o -Name datacenter -SwitchName datacenter; Write-Step "reconnect $o datacenter" }
                'storageoff' { $o = Get-Owner22; $s = "storage-$($a[1])"; Write-Step "disconnect $o $s"; Disconnect-VMNetworkAdapter -VMName $o -Name $s; Start-Sleep ([int]$a[2]); Connect-VMNetworkAdapter -VMName $o -Name $s -SwitchName $s; Write-Step "reconnect $o $s" }
                'sanreset' { Write-Step 'power off SAN01'; Stop-VM SAN01 -TurnOff -Force; Start-Sleep ([int]$a[1]); Start-VM SAN01; Write-Step 'power on SAN01' }
                'gwstop' {
                    $vms = $a[1].Split('+')
                    foreach ($v in $vms) { Invoke-Guest $v { Stop-Service PBIEgwService -Force }; Write-Step "gateway stopped on $v" }
                    Start-Sleep ([int]$a[2])
                    foreach ($v in $vms) { Invoke-Guest $v { Start-Service PBIEgwService }; Write-Step "gateway started on $v" }
                }
                default { throw "Unknown fault step $step" }
            }
            Write-Step "$step -> $(Get-Owners)"
        }
    }
    Scenario {
        # Server-side changes for the gateway connection tests (Test-GatewayConnection.ps1) on SQL22\INST22. Steps (comma-separated):
        # principals | windb | blockport | unblockport | openbrowser | closebrowser | gwoff | gwon | trustsql:<pattern>
        # selfsigned | winonly | strict | restore (the last four restart the FCI role) | tlsprobe | audit:on|show|off | insert:<n> | errorlog:<minutes>
        $i = $instances | Where-Object Key -eq '22'
        $group = "SQL Server ($($i.Instance))"
        $instKey = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL$($i.Major).$($i.Instance)\MSSQLServer"
        $gwIps = ($guests | Where-Object Name -like 'GW*').Ip
        $server = "$($i.Network).$domain,$($i.Port)"
        function Invoke-Sql22([string]$Text, [hashtable]$Parameters = @{}, [string]$Database = 'master') {
            Assert-Task SQLN1 (Invoke-GuestTask SQLN1 @'
param($Data)
# Trusts any certificate so that the helper also works while the selfsigned scenario is active.
$c = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$($Data.server);Database=$($Data.database);Integrated Security=True;Encrypt=True;TrustServerCertificate=True")
try {
    $c.Open(); $cmd = $c.CreateCommand(); $cmd.CommandTimeout = 300; $cmd.CommandText = $Data.text
    foreach ($p in $Data.parameters.PSObject.Properties) { [void]$cmd.Parameters.AddWithValue($p.Name, [string]$p.Value) }
    $r = $cmd.ExecuteReader()
    do { while ($r.Read()) { (0..($r.FieldCount - 1) | ForEach-Object { $r[$_] }) -join ' | ' } } while ($r.NextResult())
} finally { $c.Dispose() }
'@ @{ server = $server; database = $Database; text = $Text; parameters = $Parameters } 15)
        }
        function Set-Instance([hashtable]$Values) {
            # The FCI registry is checkpointed by the cluster: write on both nodes, then restart the role.
            foreach ($n in 'SQLN1', 'SQLN2') {
                Invoke-Guest $n {
                    param($Key, $Values, $Fqdn)
                    foreach ($k in $Values.Keys) {
                        $v = $Values[$k]
                        if ($v -eq 'domain-cert') {
                            $v = (Get-ChildItem Cert:\LocalMachine\My | Where-Object Subject -eq "CN=$Fqdn" | Sort-Object NotAfter -Descending | Select-Object -First 1).Thumbprint.ToLowerInvariant()
                        }
                        $path, $name = if ($k -eq 'LoginMode') { $Key, $k } else { "$Key\SuperSocketNetLib", $k }
                        $type = if ($v -is [int]) { 'DWord' } else { 'String' }
                        $null = New-ItemProperty $path -Name $name -Value $v -PropertyType $type -Force
                    }
                } -Arguments @($instKey, $Values, "$($i.Network).$domain")
            }
            Invoke-Guest SQLN1 {
                param($Group)
                $g = Get-ClusterGroup -Name $Group
                $null = Stop-ClusterGroup -InputObject $g -Wait 120
                $null = Start-ClusterGroup -InputObject $g -Wait 180
                "$Group " + (Get-ClusterGroup -Name $Group).State + ' on ' + (Get-ClusterGroup -Name $Group).OwnerNode
            } -Arguments @($group)
        }
        function Set-CertParked([bool]$Park) {
            # With an empty Certificate value SQL Server still auto-selects a valid store certificate whose subject is the FQDN,
            # so the selfsigned scenario moves it to a side store (private-key link included) and restore moves it back.
            foreach ($n in 'SQLN1', 'SQLN2') {
                Invoke-Guest $n {
                    param($Park, $Fqdn)
                    $from, $to = if ($Park) { 'My', 'LabParked' } else { 'LabParked', 'My' }
                    $src = [System.Security.Cryptography.X509Certificates.X509Store]::new($from, 'LocalMachine'); $src.Open('ReadWrite')
                    $dst = [System.Security.Cryptography.X509Certificates.X509Store]::new($to, 'LocalMachine'); $dst.Open('ReadWrite')
                    $moved = foreach ($c in @($src.Certificates | Where-Object Subject -eq "CN=$Fqdn")) { $dst.Add($c); $src.Remove($c); $c.Thumbprint }
                    $src.Close(); $dst.Close()
                    "$env:COMPUTERNAME $from -> $to : $($moved -join ',')"
                } -Arguments @($Park, "$($i.Network).$domain")
            }
        }
        function Set-Block([int]$Port, [string]$Protocol, [bool]$On) {
            foreach ($n in 'SQLN1', 'SQLN2') {
                Invoke-Guest $n {
                    param($Port, $Protocol, $On, $From)
                    $name = "LabBlock-$Protocol-$Port"
                    Remove-NetFirewallRule -Name $name -ErrorAction SilentlyContinue
                    if ($On) { $null = New-NetFirewallRule -Name $name -DisplayName $name -Direction Inbound -Protocol $Protocol -LocalPort $Port -RemoteAddress $From -Action Block }
                    "$env:COMPUTERNAME $name " + $(if ($On) { 'on' } else { 'off' })
                } -Arguments @($Port, $Protocol, $On, $gwIps)
            }
        }
        foreach ($step in @($Cfg.steps -split ',')) {
            $a = $step.Trim().Split(':')
            Write-Step $step
            switch ($a[0]) {
                'principals' {
                    # A domain account for Windows authentication and a SQL login without a user in the mirrored database.
                    Invoke-Guest DC01 {
                        param($Pw)
                        $s = ConvertTo-SecureString $Pw -AsPlainText -Force
                        if (Get-ADUser -Filter "SamAccountName -eq 'fabric-win'") { Set-ADAccountPassword fabric-win -NewPassword $s -Reset }
                        else { New-ADUser -Name fabric-win -SamAccountName fabric-win -AccountPassword $s -Enabled $true -PasswordNeverExpires $true }
                        'ONPREM\fabric-win ready'
                    } -Arguments @($Sec.win)
                    Invoke-Sql22 @"
IF SUSER_ID(N'$netbios\fabric-win') IS NULL CREATE LOGIN [$netbios\fabric-win] FROM WINDOWS;
DECLARE @Sql nvarchar(max) = CASE WHEN SUSER_ID(N'fabric_nouser') IS NULL
    THEN N'CREATE LOGIN fabric_nouser WITH PASSWORD = ' + QUOTENAME(@Password, '''')
    ELSE N'ALTER LOGIN fabric_nouser WITH PASSWORD = ' + QUOTENAME(@Password, '''') END;
EXEC (@Sql);
EXEC (N'USE FciMirrorLab;
IF USER_ID(N''$netbios\fabric-win'') IS NULL CREATE USER [$netbios\fabric-win] FOR LOGIN [$netbios\fabric-win];
GRANT CONNECT, SELECT TO [$netbios\fabric-win];
IF IS_ROLEMEMBER(N''OrdersCdcReaders'', N''$netbios\fabric-win'') <> 1 ALTER ROLE OrdersCdcReaders ADD MEMBER [$netbios\fabric-win];');
SELECT name, type_desc FROM sys.server_principals WHERE name IN (N'$netbios\fabric-win', N'fabric_nouser');
"@ @{ '@Password' = $Sec.mirror }
                }
                'windb' {
                    # A separate CDC database for a mirror that uses the Windows connection.
                    Invoke-Sql22 @"
IF DB_ID(N'FciWinAuth') IS NULL CREATE DATABASE FciWinAuth;
EXEC (N'USE FciWinAuth;
IF OBJECT_ID(N''dbo.Items'') IS NULL CREATE TABLE dbo.Items (ItemId int IDENTITY PRIMARY KEY, Note nvarchar(100) NOT NULL, CreatedUtc datetime2(3) NOT NULL DEFAULT SYSUTCDATETIME());
IF (SELECT is_cdc_enabled FROM sys.databases WHERE name = N''FciWinAuth'') = 0 EXEC sys.sp_cdc_enable_db;
IF NOT EXISTS (SELECT 1 FROM cdc.change_tables) EXEC sys.sp_cdc_enable_table @source_schema = N''dbo'', @source_name = N''Items'', @role_name = NULL, @supports_net_changes = 1;
IF USER_ID(N''$netbios\fabric-win'') IS NULL CREATE USER [$netbios\fabric-win] FOR LOGIN [$netbios\fabric-win];
GRANT CONNECT, SELECT TO [$netbios\fabric-win];
INSERT dbo.Items (Note) SELECT TOP (100) CONCAT(N''seed '', ROW_NUMBER() OVER (ORDER BY (SELECT NULL))) FROM sys.all_objects;');
SELECT COUNT(*) FROM FciWinAuth.dbo.Items;
"@
                }
                'blockport' { Set-Block $i.Port TCP $true }
                'unblockport' { Set-Block $i.Port TCP $false }
                'openbrowser' {
                    # The Configure phase opens only the fixed TCP port; a named-instance lookup also needs UDP 1434.
                    foreach ($n in 'SQLN1', 'SQLN2') { Invoke-Guest $n { Remove-NetFirewallRule -Name LabAllow-UDP-1434 -ErrorAction SilentlyContinue; $null = New-NetFirewallRule -Name LabAllow-UDP-1434 -DisplayName 'SQL Server Browser UDP 1434' -Direction Inbound -Protocol UDP -LocalPort 1434 -Action Allow; "$env:COMPUTERNAME UDP 1434 open" } }
                }
                'closebrowser' { foreach ($n in 'SQLN1', 'SQLN2') { Invoke-Guest $n { Remove-NetFirewallRule -Name LabAllow-UDP-1434 -ErrorAction SilentlyContinue; "$env:COMPUTERNAME UDP 1434 closed" } } }
                'gwoff' { foreach ($v in 'GW01', 'GW02') { Invoke-Guest $v { Stop-Service PBIEgwService -Force; "$env:COMPUTERNAME " + (Get-Service PBIEgwService).Status } } }
                'gwon' { foreach ($v in 'GW01', 'GW02') { Invoke-Guest $v { Start-Service PBIEgwService; "$env:COMPUTERNAME " + (Get-Service PBIEgwService).Status } } }
                'trustsql' {
                    # trustsql:<pattern> sets SqlTrustedServers on both gateways (trustsql: clears it), then restarts the gateway service.
                    foreach ($v in 'GW01', 'GW02') {
                        Invoke-Guest $v {
                            param($Pattern)
                            $f = 'C:\Program Files\On-premises data gateway\Microsoft.PowerBI.DataMovement.Pipeline.GatewayCore.dll.config'
                            [xml]$x = Get-Content -Raw $f
                            $s = $x.SelectSingleNode("//setting[@name='SqlTrustedServers']")
                            $s.SelectSingleNode('value').InnerText = $Pattern
                            $x.Save($f)
                            Restart-Service PBIEgwService -Force
                            "$env:COMPUTERNAME SqlTrustedServers='$Pattern' " + (Get-Service PBIEgwService).Status
                        } -Arguments @([string]$a[1])
                    }
                }
                'selfsigned' { Set-CertParked $true; Set-Instance @{ Certificate = '' } }
                'winonly' { Set-Instance @{ LoginMode = 1 } }
                # Configuration Manager stores Force Strict Encryption as SuperSocketNetLib\ForceStrict.
                'strict' { Set-Instance @{ ForceStrict = 1 } }
                'restore' { Set-CertParked $false; Set-Instance @{ Certificate = 'domain-cert'; LoginMode = 2; ForceStrict = 0; ForceEncryption = 0 } }
                'tlsprobe' {
                    # From GW01: does a client that validates the certificate connect, compared with one that trusts it?
                    Assert-Task GW01 (Invoke-GuestTask GW01 @'
param($Data)
foreach ($trust in 'False', 'True') {
    $c = [System.Data.SqlClient.SqlConnection]::new("Server=tcp:$($Data.server);Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=$trust;Connect Timeout=15")
    try {
        $c.Open(); $cmd = $c.CreateCommand(); $cmd.CommandText = 'SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID'
        "TrustServerCertificate=$trust -> connected, encrypt_option=" + $cmd.ExecuteScalar()
    } catch { "TrustServerCertificate=$trust -> " + $_.Exception.InnerException.Message + ' ' + $_.Exception.Message.Split("`n")[0] }
    finally { $c.Dispose() }
}
'@ @{ server = $server } 5)
                }
                'audit' {
                    # audit:on|show|off - a logon trigger that records how gateway connections are encrypted.
                    $ips = ($gwIps | ForEach-Object { "N''$_''" }) -join ', '
                    switch ($a[1]) {
                        'on' {
                            Invoke-Sql22 @"
IF OBJECT_ID(N'master.dbo.LabLogonAudit') IS NULL
    CREATE TABLE master.dbo.LabLogonAudit (LoggedUtc datetime2(3) NOT NULL DEFAULT SYSUTCDATETIME(), LoginName sysname NULL, ClientAddress varchar(48) NULL, EncryptOption varchar(10) NULL, AuthScheme varchar(40) NULL, AppName nvarchar(128) NULL);
GRANT INSERT ON master.dbo.LabLogonAudit TO public;
IF EXISTS (SELECT 1 FROM sys.server_triggers WHERE name = N'LabLogonAudit') DROP TRIGGER LabLogonAudit ON ALL SERVER;
EXEC (N'CREATE TRIGGER LabLogonAudit ON ALL SERVER WITH EXECUTE AS SELF FOR LOGON AS
BEGIN
    BEGIN TRY
        INSERT master.dbo.LabLogonAudit (LoginName, ClientAddress, EncryptOption, AuthScheme, AppName)
        SELECT ORIGINAL_LOGIN(), c.client_net_address, c.encrypt_option, c.auth_scheme, APP_NAME()
        FROM sys.dm_exec_connections AS c
        WHERE c.session_id = @@SPID AND c.client_net_address IN ($ips);
    END TRY
    BEGIN CATCH
    END CATCH
END');
SELECT name, is_disabled FROM sys.server_triggers WHERE name = N'LabLogonAudit';
"@
                        }
                        'show' {
                            Invoke-Sql22 "SELECT CONVERT(varchar(23), LoggedUtc, 126), LoginName, ClientAddress, EncryptOption, AuthScheme, AppName FROM master.dbo.LabLogonAudit ORDER BY LoggedUtc; TRUNCATE TABLE master.dbo.LabLogonAudit;"
                        }
                        'off' {
                            Invoke-Sql22 "IF EXISTS (SELECT 1 FROM sys.server_triggers WHERE name = N'LabLogonAudit') DROP TRIGGER LabLogonAudit ON ALL SERVER; DROP TABLE IF EXISTS master.dbo.LabLogonAudit; SELECT COUNT(*) FROM sys.server_triggers WHERE name = N'LabLogonAudit';"
                        }
                    }
                }
                'insert' {
                    # insert:<n> - n order inserts through the workload procedure and n rows in FciWinAuth, over the trusted admin connection.
                    Invoke-Sql22 @"
DECLARE @n int = CAST(@Count AS int), @i int = 0, @Base int = (SELECT ISNULL(MAX(OrderId), 0) FROM FciMirrorLab.dbo.Orders), @Id int, @Op uniqueidentifier, @Amt decimal(12,2);
WHILE @i < @n BEGIN
    SET @i += 1; SET @Id = @Base + @i; SET @Op = NEWID(); SET @Amt = 10 + @i;
    EXEC FciMirrorLab.dbo.ApplyOrderChange @OperationId = @Op, @OrderId = @Id, @Operation = 'I', @Amount = @Amt;
END;
INSERT FciWinAuth.dbo.Items (Note) SELECT TOP (@n) CONCAT(N'insert ', SYSUTCDATETIME()) FROM sys.all_objects;
SELECT (SELECT COUNT(*) FROM FciMirrorLab.dbo.Orders), (SELECT COUNT(*) FROM FciMirrorLab.dbo.LoadEvents), (SELECT COUNT(*) FROM FciWinAuth.dbo.Items);
"@ @{ '@Count' = $a[1] } -Database FciMirrorLab | Select-Object -Last 1
                }
                'errorlog' {
                    Invoke-Sql22 @"
DECLARE @Since datetime = DATEADD(minute, -CAST(@Minutes AS int), GETDATE());
DECLARE @Log TABLE (LogDate datetime, ProcessInfo nvarchar(64), Text nvarchar(max));
DECLARE @n int = 0;
WHILE @n < 6 BEGIN
    BEGIN TRY INSERT @Log EXEC sys.xp_readerrorlog @n, 1; END TRY BEGIN CATCH END CATCH;
    SET @n += 1;
END;
SELECT CONVERT(varchar(19), LogDate, 126), Text FROM @Log
WHERE LogDate >= @Since AND (Text LIKE N'Login failed%' OR Text LIKE N'%18456%' OR Text LIKE N'%encrypt%' OR Text LIKE N'%certificate%' OR Text LIKE N'%TLS%' OR Text LIKE N'%SSL%' OR Text LIKE N'%authentication mode%')
ORDER BY LogDate;
"@ @{ '@Minutes' = $a[1] }
                }
                default { throw "Unknown scenario step $step" }
            }
        }
    }
    Status {
        Get-VM | Select-Object Name, State, Uptime | Format-Table -AutoSize
        Get-Volume -DriveLetter F -ErrorAction SilentlyContinue | Select-Object @{n='FreeGb';e={[int]($_.SizeRemaining/1GB)}} | Format-Table -AutoSize
        if (Test-Path $mediaDir) { Get-ChildItem $mediaDir -Recurse -File | Select-Object Name, @{n='MB';e={[int]($_.Length/1MB)}} | Format-Table -AutoSize }
    }
    Exec {
        # Ad-hoc script for diagnosis: runs $Cfg.script on the host, or in guest $Cfg.vm (task mode with $Cfg.task).
        if ($Cfg.vm -and $Cfg.task) { Assert-Task $Cfg.vm (Invoke-GuestTask $Cfg.vm $Cfg.script $Cfg.args) }
        elseif ($Cfg.vm) { Invoke-Guest $Cfg.vm ([scriptblock]::Create($Cfg.script)) | Out-String -Width 220 }
        else { & ([scriptblock]::Create($Cfg.script)) | Out-String -Width 220 }
    }
    default { throw "Unknown phase $Phase." }
}
