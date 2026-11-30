# Manual setup: nested on-premises simulation

This guide builds the nested lab. One Azure VM runs Hyper-V and hosts six guests that make up a small on-premises
datacenter:

- a domain controller with DNS and an enterprise certificate authority;
- an iSCSI SAN;
- two SQL Server nodes in a Windows failover cluster with two FCIs, one on SQL Server 2022 and one on SQL Server 2025;
- two members of an on-premises data gateway cluster.

Each FCI keeps a single address on one subnet, with no load balancer. Fabric connects through the gateway cluster
over encrypted connections that validate the domain CA certificate. The SQL nodes are Azure Arc-enabled servers, so the
SQL Server 2025 instance can publish to OneLake with a managed identity.

Read [the conventions and helpers](README.md) first. This guide uses `Invoke-Fabric` and `ConvertTo-InlinePart` from
there and defines its own host helpers below.

**Prerequisites:**

- a Fabric capacity and a workspace on it. The lab used the workspace from step 12 of the [FCI guide](fci.md).
- 16 vCPU of quota for the Esv5 family in the region.

```powershell
$p = 'fmnst'; $loc = 'swedencentral'; $rg = "$p-rg"; $hostVm = "$p-host"
$hostPassword = '<password>'                    # administrator nestadmin of the Azure VM
$workspaceId = '<workspace-id>'
$Lab = [ordered]@{
    domain = 'onprem.test'; netbios = 'ONPREM'
    admin = '<password>'                        # Administrator of every guest, later ONPREM\Administrator
    sql22 = '<password>'; sql25 = '<password>'  # service accounts ONPREM\svc-sql22 and ONPREM\svc-sql25
    sa = '<password>'                           # sa of both FCIs, disabled by the source scripts
    mirror = '<password>'                       # SQL login fabric_reader of the Fabric connections
    hostUser = 'nestadmin'; hostPassword = $hostPassword
}
```

Address plan:

| Address | Use |
|---|---|
| `10.78.0.0/24`, subnet `host` `10.78.0.0/26` | Azure VNet |
| `10.78.0.4` | host VM `$p-host` |
| `192.168.50.0/24` | internal switch `datacenter`, NAT `labnat`; host interface `192.168.50.1` |
| `192.168.50.10` | DC01: domain controller, DNS, CA, file share witness |
| `192.168.50.20` | SAN01: iSCSI target |
| `192.168.50.31`, `.32` | SQLN1, SQLN2: cluster nodes |
| `192.168.50.40` | cluster name `SQLCLU` |
| `192.168.50.41` | FCI `SQL22\INST22`, SQL Server 2022, TCP 14331 |
| `192.168.50.42` | FCI `SQL25\INST25`, SQL Server 2025, TCP 14332 |
| `192.168.50.51`, `.52` | GW01, GW02: gateway members |
| `192.168.51.0/24`, `192.168.52.0/24` | private switches `storage-a`, `storage-b`: SAN01 `.20`, SQLN1 `.31`, SQLN2 `.32` |

## Host helpers

Every guest step runs on the host. The host reaches the guests with PowerShell Direct over the VM bus, so no route is
needed from the workstation to the guests. `Invoke-Host` sends a script block to the host as a managed Run Command
running as SYSTEM. It passes `$Lab` and the step values `$Data` as JSON.

```powershell
function Invoke-Host([scriptblock]$Script, [hashtable]$Data = @{}, [int]$TimeoutMinutes = 90) {
    $labJson = ($Lab | ConvertTo-Json -Compress).Replace("'", "''")
    $dataJson = ($Data | ConvertTo-Json -Depth 5 -Compress).Replace("'", "''")
    $file = New-TemporaryFile
    try {
        Set-Content $file "`$LabJson = '$labJson'`n`$DataJson = '$dataJson'`n$HostPrelude`n$Script" -Encoding UTF8
        az vm run-command create -g $rg --vm-name $hostVm -n LabStep --script "@$file" `
            --timeout-in-seconds ($TimeoutMinutes * 60) -o none
        az vm run-command show -g $rg --vm-name $hostVm -n LabStep --instance-view `
            --query 'instanceView.{state:executionState, output:output, error:error}' -o yaml
        az vm run-command delete -g $rg --vm-name $hostVm -n LabStep --yes
    } finally { Remove-Item $file }
}
```

`$HostPrelude` runs on the host before each step. It defines the guest inventory and four helpers:

- `Invoke-Vm` runs a script block in a guest with PowerShell Direct, as `ONPREM\Administrator` by default or as the
  local Administrator with `-Local`; script blocks read host variables with `$using:`;
- `Wait-Vm` waits until a guest accepts PowerShell Direct;
- `Restart-Vm` restarts a guest and waits for it;
- `Invoke-VmTask` runs a script block as an elevated scheduled task under `ONPREM\Administrator`. The failover
  cluster cmdlets, SQL Server Setup, certificate enrollment and gateway registration need the full token and the
  network credentials of a logged-on domain account. The task body sees `$Lab` and the values passed in `-TaskData`
  as `$Data`.

```powershell
$HostPrelude = @'
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$Lab = $LabJson | ConvertFrom-Json; $Data = $DataJson | ConvertFrom-Json
$domain = $Lab.domain; $netbios = $Lab.netbios; $pw = $Lab.admin
$media = 'F:\Lab\Media'; $vms = 'F:\Lab\VMs'; $base = 'F:\Lab\VMs\base-ws2022.vhdx'
$guests = @(
    @{ Name = 'DC01';  Ip = '192.168.50.10'; Cpu = 2; Gb = 4;  Storage = @();                               DataGb = 0;   Dvd = 0 }
    @{ Name = 'SAN01'; Ip = '192.168.50.20'; Cpu = 2; Gb = 4;  Storage = @('192.168.51.20', '192.168.52.20'); DataGb = 400; Dvd = 0 }
    @{ Name = 'SQLN1'; Ip = '192.168.50.31'; Cpu = 4; Gb = 16; Storage = @('192.168.51.31', '192.168.52.31'); DataGb = 0;   Dvd = 2 }
    @{ Name = 'SQLN2'; Ip = '192.168.50.32'; Cpu = 4; Gb = 16; Storage = @('192.168.51.32', '192.168.52.32'); DataGb = 0;   Dvd = 2 }
    @{ Name = 'GW01';  Ip = '192.168.50.51'; Cpu = 2; Gb = 8;  Storage = @();                               DataGb = 0;   Dvd = 0 }
    @{ Name = 'GW02';  Ip = '192.168.50.52'; Cpu = 2; Gb = 8;  Storage = @();                               DataGb = 0;   Dvd = 0 }
) | ForEach-Object { [pscustomobject]$_ }
function Get-Cred([string]$Vm, [switch]$Local) {
    $user = if ($Local) { "$Vm\Administrator" } else { "$netbios\Administrator" }
    [pscredential]::new($user, (ConvertTo-SecureString $pw -AsPlainText -Force))
}
function Invoke-Vm([string]$Vm, [scriptblock]$Script, [switch]$Local) {
    Invoke-Command -VMName $Vm -Credential (Get-Cred $Vm -Local:$Local) -ScriptBlock $Script
}
function Wait-Vm([string]$Vm, [switch]$Local) {
    while ($true) { try { $null = Invoke-Vm $Vm { 1 } -Local:$Local; return } catch { Start-Sleep -Seconds 10 } }
}
function Restart-Vm([string]$Vm, [switch]$Local) {
    Invoke-Vm $Vm { shutdown.exe /r /t 3 /f } -Local:$Local; Start-Sleep -Seconds 45; Wait-Vm $Vm -Local:$Local
}
function Invoke-VmTask([string]$Vm, [scriptblock]$Script, [hashtable]$TaskData = @{}) {
    $taskJson = ($TaskData | ConvertTo-Json -Depth 5 -Compress).Replace("'", "''")
    $text = "`$ErrorActionPreference = 'Stop'`n`$Lab = '$($LabJson.Replace("'", "''"))' | ConvertFrom-Json`n" +
            "`$Data = '$taskJson' | ConvertFrom-Json`n$Script"
    Invoke-Vm $Vm {
        $dir = 'C:\Lab\Task'; [void](New-Item $dir -ItemType Directory -Force)
        Remove-Item "$dir\task.out" -ErrorAction SilentlyContinue
        Set-Content "$dir\body.ps1" $using:text -Encoding UTF8
        $action = New-ScheduledTaskAction -Execute powershell.exe `
            -Argument "-NoProfile -ExecutionPolicy Bypass -Command & '$dir\body.ps1' *> '$dir\task.out'"
        $null = Register-ScheduledTask -TaskName LabTask -Action $action -User ($using:netbios + '\Administrator') `
            -Password $using:pw -RunLevel Highest -Force
        Start-ScheduledTask -TaskName LabTask
        do { Start-Sleep -Seconds 5 } while (!(Test-Path "$dir\task.out") -or (Get-ScheduledTask -TaskName LabTask).State -eq 'Running')
        Unregister-ScheduledTask -TaskName LabTask -Confirm:$false
        Get-Content "$dir\task.out"; Remove-Item "$dir\body.ps1", "$dir\task.out"
    }
}
'@
```

The helpers pass secrets in clear text inside the Run Command script and the task file. The automation sends them as
Run Command protected parameters and deletes the task files in the guest after each run.
[NestedHost.ps1](../../labs/nested/NestedHost.ps1) holds the idempotent version of every step below, and
[Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) runs one phase at a time.

## Step 1: RG, VNet and host VM

![Step 1](img/nested-step01.svg)

**Creates:**

- the resource group `$p-rg` and the VNet `$p-vnet` with subnet `host`;
- the host VM `$p-host` (Standard_E16s_v5, Windows Server 2022) with a NIC at `10.78.0.4`, a 256 GB OS disk and a
  1 TB data disk.

The Esv5 family supports nested virtualization, and 16 vCPU with 128 GiB fit the six guests. ReadOnly caching on the
data disk speeds up the guest VHDX reads. The subnet keeps default outbound access, so the host and, through its NAT,
the guests reach Windows Update, the download sites, Azure Arc and Fabric. No public IP address is needed.

```powershell
az group create -n $rg -l $loc --tags purpose=fabric-nested-lab -o none
az network vnet create -g $rg -n "$p-vnet" --address-prefixes 10.78.0.0/24 `
    --subnet-name host --subnet-prefixes 10.78.0.0/26 -o none
az network vnet subnet update -g $rg --vnet-name "$p-vnet" -n host --default-outbound-access true -o none
az network nic create -g $rg -n "$hostVm-nic" --vnet-name "$p-vnet" --subnet host --private-ip-address 10.78.0.4 -o none
az vm create -g $rg -n $hostVm --size Standard_E16s_v5 `
    --image MicrosoftWindowsServer:WindowsServer:2022-datacenter-g2:latest --nics "$hostVm-nic" `
    --os-disk-size-gb 256 --storage-sku Premium_LRS --security-type TrustedLaunch `
    --data-disk-sizes-gb 1024 --data-disk-caching ReadOnly `
    --admin-username nestadmin --admin-password $hostPassword -o none
```

**Check:** `az vm get-instance-view -g $rg -n $hostVm --query "instanceView.statuses[1].displayStatus"` returns
`VM running`.

Automated by [New-NestedHost.ps1](../../labs/nested/New-NestedHost.ps1).

## Step 2: Hyper-V role

![Step 2](img/nested-step02.svg)

**Sets:** the Hyper-V role with its PowerShell module and the failover clustering PowerShell tools on the host, then
restarts the host.

```powershell
Invoke-Host { Install-WindowsFeature Hyper-V, Hyper-V-PowerShell, RSAT-Clustering-PowerShell -IncludeManagementTools }
az vm restart -g $rg -n $hostVm -o none
```

**Check:** `Invoke-Host { (Get-WindowsFeature Hyper-V).InstallState }` returns `Installed`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase HyperV`.

## Step 3: Data volume, virtual switches and NAT

![Step 3](img/nested-step03.svg)

**Creates:**

- volume `F:` on the data disk, with folders `F:\Lab\Media` and `F:\Lab\VMs` as the Hyper-V default paths;
- the internal switch `datacenter`, with the host interface at `192.168.50.1`;
- the NAT `labnat`, which gives the datacenter network outbound access through the host;
- the private switches `storage-a` and `storage-b`, which only the guests share. They carry the two iSCSI paths.

```powershell
Invoke-Host {
    Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Sort-Object Size -Descending | Select-Object -First 1 |
        Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -UseMaximumSize -DriveLetter F |
        Format-Volume -FileSystem NTFS -NewFileSystemLabel Lab -AllocationUnitSize 65536 -Confirm:$false | Out-Null
    foreach ($d in 'F:\Lab', $media, $vms) { [void](New-Item -ItemType Directory -Force $d) }
    Set-VMHost -VirtualHardDiskPath $vms -VirtualMachinePath $vms
    $null = New-VMSwitch -Name datacenter -SwitchType Internal
    foreach ($s in 'storage-a', 'storage-b') { $null = New-VMSwitch -Name $s -SwitchType Private }
    $null = New-NetIPAddress -InterfaceAlias 'vEthernet (datacenter)' -IPAddress 192.168.50.1 -PrefixLength 24
    $null = New-NetNat -Name labnat -InternalIPInterfaceAddressPrefix 192.168.50.0/24
    Get-VMSwitch | Format-Table Name, SwitchType; Get-NetNat | Format-Table Name, InternalIPInterfaceAddressPrefix
}
```

**Check:** the output lists the three switches and `labnat` with `192.168.50.0/24`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Network`.

## Step 4: Installation media

![Step 4](img/nested-step04.svg)

**Creates in `F:\Lab\Media`:**

- the Windows Server 2022 evaluation ISO;
- the SQL Server 2022 Developer ISO;
- the SQL Server 2025 Enterprise Developer ISO, downloaded with the SQL Server installation bootstrapper;
- the on-premises data gateway installer;
- the Azure Connected Machine agent;
- the PowerShell 7 zip package for the gateway members.

The SQL Server 2025 bootstrapper waits forever when it runs as SYSTEM without a user profile, so it runs as a
scheduled task under the host administrator.

```powershell
Invoke-Host -TimeoutMinutes 60 {
    [void](New-Item -ItemType Directory -Force "$media\SQL2022", "$media\SQL2025")
    $files = [ordered]@{
        'WS2022.iso' = 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US'
        'SQL2022\SQLServer2022-x64-ENU-Dev.iso' = 'https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-x64-ENU-Dev.iso'
        'SQL2025-SSEI-EntDev.exe' = 'https://go.microsoft.com/fwlink/?linkid=2344711'
        'GatewayInstall.exe' = 'https://go.microsoft.com/fwlink/?LinkId=2116849'
        'AzureConnectedMachineAgent.msi' = 'https://aka.ms/AzureConnectedMachineAgent'
    }
    foreach ($f in $files.Keys) { curl.exe -sSL --retry 3 -o "$media\$f" $files[$f] }
    $release = Invoke-RestMethod https://api.github.com/repos/PowerShell/PowerShell/releases/latest -Headers @{ 'User-Agent' = 'lab' }
    $zip = $release.assets | Where-Object name -like 'PowerShell-*-win-x64.zip' | Select-Object -First 1
    curl.exe -sSL --retry 3 -o "$media\$($zip.name)" $zip.browser_download_url
    $action = New-ScheduledTaskAction -Execute "$media\SQL2025-SSEI-EntDev.exe" `
        -Argument "/ACTION=Download /MEDIAPATH=$media\SQL2025 /MEDIATYPE=ISO /LANGUAGE=en-US /QUIET"
    $null = Register-ScheduledTask -TaskName SSEI -Action $action -User $Lab.hostUser -Password $Lab.hostPassword -RunLevel Highest -Force
    Start-ScheduledTask -TaskName SSEI
    do { Start-Sleep -Seconds 15 } while ((Get-ScheduledTask -TaskName SSEI).State -eq 'Running')
    Unregister-ScheduledTask -TaskName SSEI -Confirm:$false
    Get-ChildItem $media -Recurse -File | Format-Table FullName, @{ n = 'MB'; e = { [int]($_.Length / 1MB) } }
}
```

**Check:** the list shows the three ISOs, the gateway installer, the agent package and the PowerShell zip.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Media`.

## Step 5: Windows Server base image

![Step 5](img/nested-step05.svg)

**Creates:** `F:\Lab\VMs\base-ws2022.vhdx`, a read-only generation 2 disk with Windows Server 2022 Datacenter
(Desktop Experience). It has an EFI system partition, an MSR partition and an NTFS OS partition. Every guest starts
from a differencing disk on this base, so the image is applied once.

The image is made bootable with the `bcdboot.exe` of the applied image. The host's newer `bcdboot.exe` expects
Secure Boot 2023 boot files that the Windows Server 2022 media doesn't contain.

```powershell
Invoke-Host -TimeoutMinutes 45 {
    $iso = Mount-DiskImage -ImagePath "$media\WS2022.iso" -PassThru
    $wim = "$(($iso | Get-Volume).DriveLetter):\sources\install.wim"
    $image = Get-WindowsImage -ImagePath $wim | Where-Object ImageName -like '*Datacenter*Desktop*' | Select-Object -First 1
    $tmp = "$vms\base-build.vhdx"
    $null = New-VHD -Path $tmp -SizeBytes 127GB -Dynamic
    $disk = Mount-VHD $tmp -PassThru | Get-Disk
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
    cmd /c "${w}:\Windows\System32\bcdboot.exe ${w}:\Windows /s ${s}: /f UEFI"
    Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber | Remove-PartitionAccessPath -AccessPath "${s}:\"
    Dismount-VHD $tmp; Dismount-DiskImage -ImagePath "$media\WS2022.iso" | Out-Null
    Move-Item $tmp $base; Set-ItemProperty $base -Name IsReadOnly -Value $true
    Get-Item $base | Format-Table FullName, @{ n = 'MB'; e = { [int]($_.Length / 1MB) } }
}
```

**Check:** `bcdboot` reports `Boot files successfully created` and the base disk is about 10 GB.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase BaseImage`.

## Step 6: Guest VMs

![Step 6](img/nested-step06.svg)

**Creates:** six generation 2 guests with static memory, the sizes of the address plan and these settings:

- a differencing OS disk and an `unattend.xml` that sets the computer name, UTC time, RDP and the Administrator
  password, and skips OOBE;
- a NIC on `datacenter` for every guest, plus NICs on `storage-a` and `storage-b` for SAN01, SQLN1 and SQLN2;
- a 400 GB data disk on SAN01 for the LUNs;
- two DVD drives on each SQL node, one for each SQL Server ISO;
- automatic start with the host, no checkpoints, and the Guest Service Interface for file copies from the host.

Inside each guest the NICs are renamed after their switch by MAC address and get static addresses. Only `datacenter`
has a gateway and registers in DNS. The storage NICs get interface metric 50. DNS points to DC01, with the Azure
resolver `168.63.129.16` as the second server until the domain exists.

```powershell
Invoke-Host -TimeoutMinutes 60 {
    foreach ($g in $guests) {
        $dir = "$vms\$($g.Name)"; [void](New-Item -ItemType Directory -Force $dir)
        $osDisk = "$dir\$($g.Name)-os.vhdx"
        $null = New-VHD -Path $osDisk -ParentPath $base -Differencing
        $unattend = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>$($g.Name)</ComputerName><TimeZone>UTC</TimeZone>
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
      <UserAccounts><AdministratorPassword><Value>$pw</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>
      <OOBE><HideEULAPage>true</HideEULAPage><SkipMachineOOBE>true</SkipMachineOOBE><SkipUserOOBE>true</SkipUserOOBE><ProtectYourPC>3</ProtectYourPC></OOBE>
    </component>
  </settings>
</unattend>
"@
        $part = Mount-VHD $osDisk -Passthru | Get-Disk | Get-Partition | Where-Object Type -eq 'Basic'
        if (!$part.DriveLetter) { $part | Add-PartitionAccessPath -AssignDriveLetter; $part = Get-Partition -DiskNumber $part.DiskNumber -PartitionNumber $part.PartitionNumber }
        [void](New-Item -ItemType Directory -Force "$($part.DriveLetter):\Windows\Panther")
        Set-Content "$($part.DriveLetter):\Windows\Panther\unattend.xml" $unattend -Encoding UTF8
        Dismount-VHD $osDisk
        $vm = New-VM -Name $g.Name -Generation 2 -MemoryStartupBytes ($g.Gb * 1GB) -VHDPath $osDisk -SwitchName datacenter -Path $vms
        Set-VMMemory $vm -DynamicMemoryEnabled $false
        Set-VMProcessor $vm -Count $g.Cpu
        Set-VM $vm -AutomaticStartAction Start -AutomaticStopAction ShutDown -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
        Enable-VMIntegrationService -VMName $g.Name -Name 'Guest Service Interface'
        Get-VMNetworkAdapter -VMName $g.Name | Rename-VMNetworkAdapter -NewName datacenter
        if ($g.Storage) { foreach ($s in 'storage-a', 'storage-b') { Add-VMNetworkAdapter -VMName $g.Name -SwitchName $s -Name $s } }
        if ($g.DataGb) {
            $null = New-VHD -Path "$dir\$($g.Name)-data.vhdx" -SizeBytes ($g.DataGb * 1GB) -Dynamic
            Add-VMHardDiskDrive -VMName $g.Name -Path "$dir\$($g.Name)-data.vhdx"
        }
        for ($d = 0; $d -lt $g.Dvd; $d++) { Add-VMDvdDrive -VMName $g.Name }
        Start-VM $vm
    }
    foreach ($g in $guests) {
        Wait-Vm $g.Name -Local
        $macs = Get-VMNetworkAdapter -VMName $g.Name | ForEach-Object { @{ Name = $_.Name; Mac = $_.MacAddress -replace '(..)(?!$)', '$1-' } }
        $ips = @{ datacenter = $g.Ip }; if ($g.Storage) { $ips['storage-a'] = $g.Storage[0]; $ips['storage-b'] = $g.Storage[1] }
        Invoke-Vm $g.Name -Local {
            foreach ($m in $using:macs) {
                $nic = Get-NetAdapter | Where-Object MacAddress -eq $m.Mac
                Rename-NetAdapter -InputObject $nic -NewName $m.Name
                Set-NetIPInterface -InterfaceAlias $m.Name -Dhcp Disabled
                $ip = ($using:ips)[$m.Name]
                if ($m.Name -eq 'datacenter') {
                    $null = New-NetIPAddress -InterfaceAlias $m.Name -IPAddress $ip -PrefixLength 24 -DefaultGateway 192.168.50.1
                } else {
                    $null = New-NetIPAddress -InterfaceAlias $m.Name -IPAddress $ip -PrefixLength 24
                    Set-NetIPInterface -InterfaceAlias $m.Name -InterfaceMetric 50
                    Set-DnsClient -InterfaceAlias $m.Name -RegisterThisConnectionsAddress $false
                }
            }
            Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses 192.168.50.10, 168.63.129.16
            Enable-NetFirewallRule -Name FPS-ICMP4-ERQ-In
            "$env:COMPUTERNAME " + ((Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -like '192.168.*').IPAddress -join ',')
        }
    }
}
```

**Check:** each guest prints its name and its addresses, for example `SQLN1 192.168.50.31,192.168.51.31,192.168.52.31`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Guests`.

## Step 7: Domain, service accounts, witness share and CA

![Step 7](img/nested-step07.svg)

**Creates on DC01:**

- the forest `onprem.test` (NetBIOS `ONPREM`) with integrated DNS, forwarding to the Azure resolver;
- the service accounts `svc-sql22` and `svc-sql25`, one for each FCI;
- the share `\\DC01\Witness` for the cluster quorum;
- the enterprise root CA `ONPREM-CA`, with enrollment on the `WebServer` template granted to `Domain Computers`.
  SQL Server certificates come from the domain PKI, as they do in most on-premises estates.

```powershell
Invoke-Host -TimeoutMinutes 45 {
    Invoke-Vm DC01 -Local {
        $null = Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools
        $null = Install-ADDSForest -DomainName $using:domain -DomainNetbiosName $using:netbios -InstallDns -NoRebootOnCompletion -Force `
            -SafeModeAdministratorPassword (ConvertTo-SecureString $using:pw -AsPlainText -Force) -WarningAction SilentlyContinue
    }
    Stop-VM DC01 -Force; Start-VM DC01; Start-Sleep -Seconds 90; Wait-Vm DC01
    $accounts = @(@{ Name = 'svc-sql22'; Password = $Lab.sql22 }, @{ Name = 'svc-sql25'; Password = $Lab.sql25 })
    Invoke-Vm DC01 {
        while (!(Get-ADDomain -ErrorAction SilentlyContinue)) { Start-Sleep -Seconds 15 }
        Set-DnsServerForwarder -IPAddress 168.63.129.16
        Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses 127.0.0.1
        foreach ($a in $using:accounts) {
            New-ADUser -Name $a.Name -SamAccountName $a.Name -UserPrincipalName "$($a.Name)@$using:domain" -Enabled $true `
                -AccountPassword (ConvertTo-SecureString $a.Password -AsPlainText -Force) -PasswordNeverExpires $true -CannotChangePassword $true
        }
        [void](New-Item C:\Witness -ItemType Directory -Force)
        $null = New-SmbShare -Name Witness -Path C:\Witness -FullAccess "$using:netbios\Domain Admins"
    }
    Invoke-VmTask DC01 {
        $null = Install-WindowsFeature ADCS-Cert-Authority -IncludeManagementTools
        $null = Install-AdcsCertificationAuthority -CAType EnterpriseRootCA -CACommonName "$($Lab.netbios)-CA" -KeyLength 2048 `
            -HashAlgorithmName SHA256 -ValidityPeriod Years -ValidityPeriodUnits 5 -Force
        $dn = ($Lab.domain -split '\.' | ForEach-Object { "DC=$_" }) -join ','
        dsacls.exe "CN=WebServer,CN=Certificate Templates,CN=Public Key Services,CN=Services,CN=Configuration,$dn" `
            /G "$($Lab.netbios)\Domain Computers:CA;Enroll" | Out-Null
        "CA service: $((Get-Service CertSvc).Status)"
    }
}
```

**Check:** the output ends with `CA service: Running`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Domain`.

## Step 8: Join the guests to the domain

![Step 8](img/nested-step08.svg)

**Sets:** DNS on DC01 only, then domain membership for SAN01, SQLN1, SQLN2, GW01 and GW02, with a restart.

```powershell
Invoke-Host {
    $members = $guests.Name | Where-Object { $_ -ne 'DC01' }
    foreach ($m in $members) {
        Invoke-Vm $m -Local {
            Set-DnsClientServerAddress -InterfaceAlias datacenter -ServerAddresses 192.168.50.10
            $c = [pscredential]::new("$using:netbios\Administrator", (ConvertTo-SecureString $using:pw -AsPlainText -Force))
            Add-Computer -DomainName $using:domain -Credential $c -Force -WarningAction SilentlyContinue
            shutdown.exe /r /t 3 /f
        }
    }
    Start-Sleep -Seconds 60
    foreach ($m in $members) { Wait-Vm $m; Invoke-Vm $m { "$env:COMPUTERNAME " + (Get-CimInstance Win32_ComputerSystem).Domain } }
}
```

**Check:** every member prints `onprem.test`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Join`.

## Step 9: iSCSI SAN and multipath I/O

![Step 9](img/nested-step09.svg)

**Creates:**

- on SAN01: the iSCSI Target Server role, volume `E:` and the target `fci`. The target admits only the storage
  addresses of the SQL nodes and maps four LUNs: `fci22-data` 64 GB, `fci22-log` 32 GB, `fci25-data` 65 GB and
  `fci25-log` 33 GB;
- on SQLN1 and SQLN2: Failover Clustering and Multipath I/O. MPIO claims iSCSI disks with round-robin. There are two
  persistent sessions per node, one over each storage switch;
- on SQLN1: the volumes `G:` FCI22-DATA, `H:` FCI22-LOG, `I:` FCI25-DATA and `J:` FCI25-LOG, all with a 64 KB
  allocation unit. Their sizes differ so that each LUN can be identified by size.

```powershell
Invoke-Host -TimeoutMinutes 60 {
    $sqlNodes = $guests | Where-Object Name -like 'SQLN*'
    $initiators = $sqlNodes.Storage | ForEach-Object { "IPAddress:$_" }
    Invoke-Vm SAN01 {
        $null = Install-WindowsFeature FS-iSCSITarget-Server -IncludeManagementTools
        Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Initialize-Disk -PartitionStyle GPT -PassThru |
            New-Partition -UseMaximumSize -DriveLetter E |
            Format-Volume -FileSystem NTFS -NewFileSystemLabel SAN -AllocationUnitSize 65536 -Confirm:$false | Out-Null
        [void](New-Item E:\iSCSI -ItemType Directory -Force)
        $null = New-IscsiServerTarget -TargetName fci -InitiatorIds $using:initiators
        foreach ($l in @(@('fci22-data', 64), @('fci22-log', 32), @('fci25-data', 65), @('fci25-log', 33))) {
            $null = New-IscsiVirtualDisk -Path "E:\iSCSI\$($l[0]).vhdx" -SizeBytes ([int64]$l[1] * 1GB)
            Add-IscsiVirtualDiskTargetMapping -TargetName fci -Path "E:\iSCSI\$($l[0]).vhdx"
        }
    }
    foreach ($g in $sqlNodes) {
        Invoke-Vm $g.Name {
            $null = Install-WindowsFeature Failover-Clustering, Multipath-IO -IncludeManagementTools
            Set-Service MSiSCSI -StartupType Automatic
        }
        Restart-Vm $g.Name; Start-Sleep -Seconds 30
        Invoke-Vm $g.Name { Enable-MSDSMAutomaticClaim -BusType iSCSI; Set-MSDSMGlobalDefaultLoadBalancePolicy -Policy RR }
        Restart-Vm $g.Name; Start-Sleep -Seconds 30
        $mine = $g.Storage
        Invoke-Vm $g.Name {
            $san = '192.168.51.20', '192.168.52.20'
            for ($i = 0; $i -lt 2; $i++) { $null = New-IscsiTargetPortal -TargetPortalAddress $san[$i] -InitiatorPortalAddress ($using:mine)[$i] }
            $target = Get-IscsiTarget | Select-Object -First 1
            for ($i = 0; $i -lt 2; $i++) {
                $null = Connect-IscsiTarget -NodeAddress $target.NodeAddress -TargetPortalAddress $san[$i] `
                    -InitiatorPortalAddress ($using:mine)[$i] -IsMultipathEnabled $true -IsPersistent $true
            }
        }
    }
    Invoke-Vm SQLN1 {
        $map = @{ 64 = 'G', 'FCI22-DATA'; 32 = 'H', 'FCI22-LOG'; 65 = 'I', 'FCI25-DATA'; 33 = 'J', 'FCI25-LOG' }
        foreach ($d in Get-Disk | Where-Object BusType -eq 'iSCSI') {
            $m = $map[[int]($d.Size / 1GB)]
            Set-Disk -Number $d.Number -IsOffline $false; Set-Disk -Number $d.Number -IsReadOnly $false
            Initialize-Disk -Number $d.Number -PartitionStyle GPT
            New-Partition -DiskNumber $d.Number -UseMaximumSize -DriveLetter $m[0] |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel $m[1] -AllocationUnitSize 65536 -Confirm:$false | Out-Null
        }
        mpclaim.exe -s -d
    }
}
```

**Check:** `mpclaim -s -d` lists four MPIO disks with policy `RR`, and each node has two iSCSI sessions
(`Get-IscsiSession`).

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase San`.

## Step 10: Windows Server failover cluster

![Step 10](img/nested-step10.svg)

**Creates:**

- the cluster `SQLCLU` at `192.168.50.40` with nodes SQLN1 and SQLN2, after a validation run;
- cluster network roles: `datacenter` carries cluster and client traffic (role 3), and `storage-a` and `storage-b`
  are excluded (role 0) because they carry iSCSI only;
- four cluster disks, named after their volume labels;
- a file share witness on `\\DC01\Witness`, with full access for the cluster computer account `SQLCLU$`.

The cluster name and the FCI addresses are ordinary IP resources on one subnet. The guests answer ARP for them
directly, so no load balancer is needed.

```powershell
Invoke-Host -TimeoutMinutes 45 {
    Invoke-VmTask SQLN1 {
        $report = Test-Cluster -Node SQLN1, SQLN2 -Include 'Inventory', 'Network', 'System Configuration', 'Storage' `
            -ReportName C:\Lab\cluster-validation -WarningAction SilentlyContinue
        "Validation report: $($report.FullName)"
        $null = New-Cluster -Name SQLCLU -Node SQLN1, SQLN2 -StaticAddress 192.168.50.40 -NoStorage -WarningAction SilentlyContinue
        $roles = @{ '192.168.50.0' = 'datacenter', 3; '192.168.51.0' = 'storage-a', 0; '192.168.52.0' = 'storage-b', 0 }
        foreach ($n in Get-ClusterNetwork) { $n.Name = $roles[$n.Address][0]; $n.Role = $roles[$n.Address][1] }
        $null = Get-ClusterAvailableDisk | Add-ClusterDisk
        foreach ($r in Get-ClusterResource | Where-Object ResourceType -eq 'Physical Disk') {
            $r.Name = (Get-CimInstance -Namespace root/MSCluster -ClassName MSCluster_Resource -Filter "Name='$($r.Name)'" |
                Get-CimAssociatedInstance -ResultClassName MSCluster_Disk |
                Get-CimAssociatedInstance -ResultClassName MSCluster_DiskPartition).VolumeLabel
        }
    }
    Invoke-Vm DC01 {
        $null = Grant-SmbShareAccess -Name Witness -AccountName "$using:netbios\SQLCLU$" -AccessRight Full -Force
        $null = icacls C:\Witness /grant "$using:netbios\SQLCLU`$:(OI)(CI)F"
    }
    Invoke-VmTask SQLN1 {
        $null = Set-ClusterQuorum -FileShareWitness \\DC01\Witness
        Get-ClusterNetwork | Format-Table Name, Address, Role
        Get-ClusterResource | Format-Table Name, ResourceType, State, OwnerNode
    }
}
```

**Check:** the output shows the three networks with roles 3, 0, 0, four online disks named `FCI22-DATA` to
`FCI25-LOG`, and an online `File Share Witness`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Cluster`.

## Step 11: SQL Server failover cluster instances

![Step 11](img/nested-step11.svg)

**Creates:** two FCIs. Each one is installed on SQLN1 with `InstallFailoverCluster`, and SQLN2 then joins it with
`AddNode`.

| | SQL Server 2022 | SQL Server 2025 |
|---|---|---|
| Network name, instance | `SQL22\INST22` | `SQL25\INST25` |
| Address on network `datacenter` | `192.168.50.41` | `192.168.50.42` |
| Cluster disks | `G:` data and tempdb, `H:` logs | `I:` data and tempdb, `J:` logs |
| Service account (engine and Agent) | `ONPREM\svc-sql22` | `ONPREM\svc-sql25` |

Both instances use mixed authentication, `ONPREM\Domain Admins` as sysadmin and instant file initialization. The host
mounts the ISO on the SQL node's DVD drive (drive 0 for 2022, drive 1 for 2025), and the task finds `setup.exe` by
product version.

```powershell
$sqlStep = {
    $i = @{
        '22' = @{ Name = 'INST22'; Network = 'SQL22'; Ip = '192.168.50.41'; Account = 'svc-sql22'; Password = $Lab.sql22; Data = 'G'; Log = 'H'; Major = 16; Iso = 'SQL2022'; Dvd = 0 }
        '25' = @{ Name = 'INST25'; Network = 'SQL25'; Ip = '192.168.50.42'; Account = 'svc-sql25'; Password = $Lab.sql25; Data = 'I'; Log = 'J'; Major = 17; Iso = 'SQL2025'; Dvd = 1 }
    }[$Data.instance]
    $iso = (Get-ChildItem "$media\$($i.Iso)" -Filter *.iso | Select-Object -First 1).FullName
    foreach ($n in 'SQLN1', 'SQLN2') {
        $dvd = @(Get-VMDvdDrive -VMName $n | Sort-Object ControllerLocation)[$i.Dvd]
        Set-VMDvdDrive -VMName $n -ControllerNumber $dvd.ControllerNumber -ControllerLocation $dvd.ControllerLocation -Path $iso
    }
    $account = "$netbios\$($i.Account)"
    $ipArg = "/FAILOVERCLUSTERIPADDRESSES=`"IPv4;$($i.Ip);datacenter;255.255.255.0`""
    $service = "/SQLSVCACCOUNT=$account /SQLSVCPASSWORD=$($i.Password) /AGTSVCACCOUNT=$account /AGTSVCPASSWORD=$($i.Password)"
    $install = "/Q /ACTION=InstallFailoverCluster /IACCEPTSQLSERVERLICENSETERMS /UpdateEnabled=False /FEATURES=SQLENGINE " +
        "/INSTANCENAME=$($i.Name) /INSTANCEID=$($i.Name) /FAILOVERCLUSTERNETWORKNAME=$($i.Network) " +
        "/FAILOVERCLUSTERGROUP=`"SQL Server ($($i.Name))`" $ipArg " +
        "/FAILOVERCLUSTERDISKS=`"FCI$($Data.instance)-DATA`" `"FCI$($Data.instance)-LOG`" /INSTALLSQLDATADIR=$($i.Data):\ " +
        "/SQLUSERDBDIR=$($i.Data):\Data /SQLUSERDBLOGDIR=$($i.Log):\Log /SQLTEMPDBDIR=$($i.Data):\TempDB " +
        "/SQLTEMPDBLOGDIR=$($i.Log):\TempDBLog $service /SQLSYSADMINACCOUNTS=`"$netbios\Domain Admins`" " +
        "/SECURITYMODE=SQL /SAPWD=$($Lab.sa) /SQLSVCINSTANTFILEINIT=True"
    $addNode = "/Q /ACTION=AddNode /IACCEPTSQLSERVERLICENSETERMS /UpdateEnabled=False /INSTANCENAME=$($i.Name) " +
        "$ipArg /CONFIRMIPDEPENDENCYCHANGE=0 $service"
    $setup = {
        $exe = Get-Volume | Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter):\setup.exe" } |
            Where-Object { (Test-Path $_) -and (Get-Item $_).VersionInfo.ProductMajorPart -eq $Data.major } | Select-Object -First 1
        $p = Start-Process -FilePath $exe -ArgumentList $Data.arguments -Wait -PassThru -NoNewWindow
        "Setup on $env:COMPUTERNAME exit code $($p.ExitCode)"
    }
    Invoke-VmTask SQLN1 $setup @{ major = $i.Major; arguments = $install }
    Invoke-VmTask SQLN2 $setup @{ major = $i.Major; arguments = $addNode }
    Invoke-Vm SQLN1 { Get-ClusterGroup "SQL Server ($($using:i.Name))" | Get-ClusterResource | Format-Table Name, State, OwnerNode }
}
foreach ($k in '22', '25') { Invoke-Host $sqlStep @{ instance = $k } 120 }
```

**Check:** both setups exit with `0` (or `3010`, restart pending), and each group lists the network name, the IP
address, two disks, SQL Server and SQL Server Agent as `Online`. On failure the cause is in
`C:\Program Files\Microsoft SQL Server\<major>0\Setup Bootstrap\Log\Summary.txt` on the node.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Sql -Data @{ instance = '22' }`
and `'25'`.

## Step 12: TLS certificates, static ports and SQL Browser

![Step 12](img/nested-step12.svg)

**Sets:**

- the `ONPREM-CA` root certificate in the trusted root store of every member, including the gateway members, so that
  they validate the SQL Server certificates;
- for each FCI, a certificate from the `WebServer` template for `SQL22.onprem.test` or `SQL25.onprem.test`, with
  the short name as a second SAN. It is requested on SQLN1, exported and imported on SQLN2. The service account gets
  read access to the private key on both nodes;
- the static ports 14331 and 14332, with the dynamic port cleared, the certificate thumbprint in the instance's
  `SuperSocketNetLib` key, and a firewall rule `SQL-<port>`;
- SQL Browser set to automatic and started. The FCI resource DLL connects to `<network name>\<instance>`, so it needs
  SQL Browser to find the static port;
- a restart of each SQL Server role so that the settings take effect.

```powershell
Invoke-Host -TimeoutMinutes 45 {
    $ca = Invoke-Vm DC01 { [Convert]::ToBase64String((Get-ChildItem Cert:\LocalMachine\Root | Where-Object Subject -like "CN=$using:netbios-CA,*").RawData) }
    foreach ($m in $guests.Name | Where-Object { $_ -ne 'DC01' }) {
        Invoke-Vm $m {
            [IO.File]::WriteAllBytes("$env:TEMP\ca.cer", [Convert]::FromBase64String($using:ca))
            $null = Import-Certificate -FilePath "$env:TEMP\ca.cer" -CertStoreLocation Cert:\LocalMachine\Root
        }
    }
    foreach ($i in @(@{ Name = 'INST22'; Network = 'SQL22'; Port = 14331; Major = 16; Account = 'svc-sql22' },
                     @{ Name = 'INST25'; Network = 'SQL25'; Port = 14332; Major = 17; Account = 'svc-sql25' })) {
        $fqdn = "$($i.Network).$domain"
        Invoke-VmTask SQLN1 -TaskData @{ fqdn = $fqdn; short = $i.Network; ca = "DC01.$domain\$netbios-CA" } {
            $dir = 'C:\Lab\Cert'; [void](New-Item $dir -ItemType Directory -Force)
            @"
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
"@ | Set-Content "$dir\$($Data.short).inf" -Encoding ASCII
            certreq.exe -new -q "$dir\$($Data.short).inf" "$dir\$($Data.short).req"
            certreq.exe -submit -q -config $Data.ca "$dir\$($Data.short).req" "$dir\$($Data.short).cer"
            certreq.exe -accept -q "$dir\$($Data.short).cer"
            $cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object Subject -eq "CN=$($Data.fqdn)" | Select-Object -First 1
            $null = Export-PfxCertificate -Cert $cert -FilePath "$dir\$($Data.short).pfx" -Password (ConvertTo-SecureString $Lab.admin -AsPlainText -Force)
        }
        $pfxPath = "C:\Lab\Cert\$($i.Network).pfx"
        $pfx = Invoke-Vm SQLN1 { [Convert]::ToBase64String([IO.File]::ReadAllBytes($using:pfxPath)) }
        $thumb = Invoke-Vm SQLN1 { (Get-ChildItem Cert:\LocalMachine\My | Where-Object Subject -eq "CN=$using:fqdn" | Select-Object -First 1).Thumbprint }
        $key = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL$($i.Major).$($i.Name)\MSSQLServer\SuperSocketNetLib"
        $account = "$netbios\$($i.Account)"; $port = $i.Port
        foreach ($n in 'SQLN1', 'SQLN2') {
            Invoke-Vm $n {
                if (!(Test-Path "Cert:\LocalMachine\My\$using:thumb")) {
                    [IO.File]::WriteAllBytes("$env:TEMP\sql.pfx", [Convert]::FromBase64String($using:pfx))
                    $null = Import-PfxCertificate -FilePath "$env:TEMP\sql.pfx" -CertStoreLocation Cert:\LocalMachine\My `
                        -Password (ConvertTo-SecureString $using:pw -AsPlainText -Force)
                    Remove-Item "$env:TEMP\sql.pfx"
                }
                $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey((Get-Item "Cert:\LocalMachine\My\$using:thumb"))
                $unique = if ($rsa -is [Security.Cryptography.RSACng]) { $rsa.Key.UniqueName } else { $rsa.CspKeyContainerInfo.UniqueKeyContainerName }
                $keyFile = "$env:ProgramData\Microsoft\Crypto\Keys\$unique", "$env:ProgramData\Microsoft\Crypto\RSA\MachineKeys\$unique" |
                    Where-Object { Test-Path $_ } | Select-Object -First 1
                $null = icacls $keyFile /grant "$($using:account):R"
                $null = New-NetFirewallRule -Name "SQL-$using:port" -DisplayName "SQL Server FCI TCP $using:port" -Direction Inbound `
                    -Protocol TCP -LocalPort $using:port -Action Allow
                Set-ItemProperty "$using:key\Tcp\IPAll" -Name TcpPort -Value "$using:port"
                Set-ItemProperty "$using:key\Tcp\IPAll" -Name TcpDynamicPorts -Value ''
                Set-ItemProperty $using:key -Name Certificate -Value ($using:thumb).ToLowerInvariant()
                Set-Service SQLBrowser -StartupType Automatic; Start-Service SQLBrowser
            }
        }
        $group = "SQL Server ($($i.Name))"
        Invoke-Vm SQLN1 {
            $null = Stop-ClusterGroup $using:group -Wait 120; $null = Start-ClusterGroup $using:group -Wait 180
            "$using:group $((Get-ClusterGroup $using:group).State) on $((Get-ClusterGroup $using:group).OwnerNode)"
        }
    }
}
```

**Check:** both groups report `Online`. Step 13 then connects with `Encrypt=True` and `TrustServerCertificate=False`,
which proves that the certificate chain and names validate.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Configure`.

## Step 13: Source databases and Fabric login

![Step 13](img/nested-step13.svg)

**Creates on each FCI:**

- database `FciMirrorLab` with `dbo.Orders`, `dbo.AppliedOperations`, `dbo.LoadEvents` and the procedure
  `dbo.ApplyOrderChange`, with `sa` disabled;
- the SQL login `fabric_reader` (with `CHECK_POLICY = ON`) and a database user.

The two instances differ in how Fabric reads changes:

- on SQL Server 2022, [source22.sql](../../labs/nested/source22.sql) enables CDC on both mirrored tables, with the
  reader role `OrdersCdcReaders` and a capture polling interval of 1 second. The login gets `CONNECT`, `SELECT` and
  membership of the reader role;
- on SQL Server 2025, mirroring reads the change feed, so [source25.sql](../../labs/nested/source25.sql) doesn't
  enable CDC. The login gets `CONNECT`, `SELECT`, `ALTER ANY EXTERNAL MIRROR`, `VIEW DATABASE PERFORMANCE STATE` and
  `VIEW DATABASE SECURITY STATE`.

The task connects through the network name with Windows authentication and full certificate validation.

```powershell
Invoke-Host -Data @{ source22 = Get-Content -Raw labs/nested/source22.sql; source25 = Get-Content -Raw labs/nested/source25.sql } {
    $grants = @{
        '22' = 'GRANT CONNECT, SELECT TO fabric_reader; ALTER ROLE OrdersCdcReaders ADD MEMBER fabric_reader;'
        '25' = 'GRANT CONNECT, SELECT, ALTER ANY EXTERNAL MIRROR, VIEW DATABASE PERFORMANCE STATE, VIEW DATABASE SECURITY STATE TO fabric_reader;'
    }
    foreach ($k in '22', '25') {
        $port = @{ '22' = 14331; '25' = 14332 }[$k]
        Invoke-VmTask SQLN1 -TaskData @{ server = "SQL$k.$domain,$port"; source = $Data."source$k"; grant = $grants[$k] } {
            $sql = [Data.SqlClient.SqlConnection]::new("Server=tcp:$($Data.server);Database=master;Integrated Security=True;Encrypt=True;TrustServerCertificate=False")
            $sql.Open()
            $login = "USE FciMirrorLab;
                CREATE LOGIN fabric_reader WITH PASSWORD = N'$($Lab.mirror.Replace("'", "''"))', CHECK_POLICY = ON;
                CREATE USER fabric_reader FOR LOGIN fabric_reader; $($Data.grant)"
            foreach ($batch in @($Data.source -split '(?im)^\s*GO\s*$') + $login) {
                if ($batch.Trim()) { $c = $sql.CreateCommand(); $c.CommandText = $batch; $c.CommandTimeout = 300; [void]$c.ExecuteNonQuery() }
            }
            $c = $sql.CreateCommand()
            $c.CommandText = "SELECT CONCAT(@@SERVERNAME, ' ', SERVERPROPERTY('ProductVersion'), ' node=', SERVERPROPERTY('ComputerNamePhysicalNetBIOS'),
                ' encrypt=', encrypt_option, ' port=', local_tcp_port) FROM sys.dm_exec_connections WHERE session_id = @@SPID"
            $c.ExecuteScalar(); $sql.Dispose()
        }
    }
}
```

**Check:** each FCI prints its name, version, owning node, `encrypt=TRUE` and its static port, for example
`SQL22\INST22 16.0.… node=SQLN1 encrypt=TRUE port=14331`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Initialize`.

## Step 14: Azure Arc on the SQL nodes

![Step 14](img/nested-step14.svg)

**Creates:** the Arc-enabled servers `SQLN1` and `SQLN2` in `$p-rg`, each with a system-assigned managed identity.
Arc then deploys the SQL Server extension and projects the instances as Arc SQL Server resources.

Inside Azure, the guests would reach the host's instance metadata service through the NAT, and the agent refuses to
onboard what looks like an Azure VM. A guest firewall rule blocks `169.254.169.254` and `169.254.169.253`, as the
[evaluation procedure for Azure VMs](https://learn.microsoft.com/en-us/azure/azure-arc/servers/plan-evaluate-on-azure-virtual-machine)
prescribes. An on-premises server needs no such rule.

```powershell
foreach ($rp in 'Microsoft.HybridCompute', 'Microsoft.GuestConfiguration', 'Microsoft.HybridConnectivity', 'Microsoft.AzureArcData') {
    az provider register -n $rp -o none
}
Invoke-Host -Data @{
    token = az account get-access-token --query accessToken -o tsv
    subscription = $sub; tenant = (az account show --query tenantId -o tsv); rg = $rg; location = $loc
} {
    $token = $Data.token; $subscription = $Data.subscription; $tenant = $Data.tenant; $group = $Data.rg; $location = $Data.location
    foreach ($n in 'SQLN1', 'SQLN2') {
        Copy-VMFile -Name $n -SourcePath "$media\AzureConnectedMachineAgent.msi" -DestinationPath C:\Lab\Media\AzureConnectedMachineAgent.msi `
            -CreateFullPath -FileSource Host -Force
        Invoke-Vm $n {
            $null = New-NetFirewallRule -Name BlockAzureImds -DisplayName 'Block Azure IMDS (nested lab)' -Direction Outbound `
                -RemoteAddress 169.254.169.254, 169.254.169.253 -Action Block
            Start-Process msiexec.exe -ArgumentList '/i C:\Lab\Media\AzureConnectedMachineAgent.msi /qn /l*v C:\Lab\arc-install.log' -Wait
            $agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
            & $agent connect --access-token $using:token --subscription-id $using:subscription --resource-group $using:group `
                --tenant-id $using:tenant --location $using:location --resource-name $env:COMPUTERNAME --cloud AzureCloud --tags 'lab=nested-fci'
            & $agent show
        }
    }
}
```

**Check:** `az resource list -g $rg --resource-type Microsoft.HybridCompute/machines --query "[].{name:name, status:properties.status}" -o table`
lists both nodes as `Connected`. After a few minutes `az resource list -g $rg --resource-type Microsoft.AzureArcData/SqlServerInstances -o table`
lists the instances.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Arc -Secret @{ armToken = '<token>' }`.

## Step 15: On-premises data gateway cluster

![Step 15](img/nested-step15.svg)

**Creates:**

- a service principal that registers the gateways without an interactive sign-in;
- on GW01 and GW02: PowerShell 7, the `DataGateway` module and the on-premises data gateway;
- the gateway cluster `$p-onprem-gateway`: GW01 creates it and GW02 joins it as a second member. Both use the same
  recovery key;
- the signed-in user as gateway cluster administrator, so that the cluster appears in Fabric for that user.

The module needs PowerShell 7 and is installed from the PowerShell Gallery package. `Install-PSResource` returned
`Not Found` in the guests, so the package is downloaded directly.

```powershell
$sp = az ad sp create-for-rbac -n "$p-gateway-sp" --query '{appId:appId, secret:password, tenant:tenant}' -o json | ConvertFrom-Json
$gatewayData = @{
    cluster = "$p-onprem-gateway"; appId = $sp.appId; secret = $sp.secret; tenant = $sp.tenant
    adminId = az ad signed-in-user show --query id -o tsv
    recoveryKey = '<recovery-key>'     # 8 or more characters; keep it to add or restore members
}
Invoke-Host -Data $gatewayData -TimeoutMinutes 60 {
    $zip = Get-ChildItem $media -Filter 'PowerShell-*-win-x64.zip' | Select-Object -First 1
    $inner = {
        $ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
        $d = Get-Content -Raw C:\Lab\Task\inner.json | ConvertFrom-Json
        function Install-GalleryModule([string]$Name) {
            $dest = "C:\Program Files\PowerShell\Modules\$Name"
            Invoke-WebRequest "https://www.powershellgallery.com/api/v2/package/$Name" -OutFile "C:\Lab\Media\$Name.zip"
            Expand-Archive "C:\Lab\Media\$Name.zip" $dest -Force
            $nuspec = [xml](Get-Content (Get-ChildItem $dest -Filter *.nuspec).FullName)
            foreach ($m in $nuspec.package.metadata.dependencies.dependency.id) { Install-GalleryModule $m }
        }
        Install-GalleryModule DataGateway
        Import-Module DataGateway
        $null = Connect-DataGatewayServiceAccount -ApplicationId $d.appId -ClientSecret (ConvertTo-SecureString $d.secret -AsPlainText -Force) -Tenant $d.tenant
        $null = Install-DataGateway -AcceptConditions -InstallerLocation C:\Lab\Media\GatewayInstall.exe
        $key = ConvertTo-SecureString $d.recoveryKey -AsPlainText -Force
        if ($env:COMPUTERNAME -eq 'GW01') {
            $null = Add-DataGatewayCluster -RecoveryKey $key -GatewayName $d.cluster -OverwriteExistingGateway
        } else {
            $id = (Get-DataGatewayCluster | Where-Object Name -eq $d.cluster).Id
            $null = Add-DataGatewayClusterMember -RecoveryKey $key -GatewayName $env:COMPUTERNAME -GatewayClusterId $id -OverwriteExistingGateway
        }
        $cluster = Get-DataGatewayCluster | Where-Object Name -eq $d.cluster
        if ($env:COMPUTERNAME -eq 'GW01') { $null = Add-DataGatewayClusterUser -GatewayClusterId $cluster.Id -PrincipalObjectId $d.adminId -AllowedDataSourceTypes $null -Role Admin }
        "CLUSTER=$($cluster.Id)"
        (Get-DataGatewayCluster -GatewayClusterId $cluster.Id).MemberGateways | Format-Table Name, Version, Status
    }
    foreach ($gw in 'GW01', 'GW02') {
        foreach ($f in $zip.FullName, "$media\GatewayInstall.exe") {
            Copy-VMFile -Name $gw -SourcePath $f -DestinationPath "C:\Lab\Media\$(Split-Path $f -Leaf)" -CreateFullPath -FileSource Host -Force
        }
        $taskData = @{ zip = "C:\Lab\Media\$($zip.Name)"; inner = "$inner"; json = ($Data | ConvertTo-Json -Compress) }
        Invoke-VmTask $gw -TaskData $taskData {
            Expand-Archive $Data.zip 'C:\Program Files\PowerShell\7' -Force
            Set-Content C:\Lab\Task\inner.ps1 $Data.inner -Encoding UTF8
            Set-Content C:\Lab\Task\inner.json $Data.json -Encoding UTF8
            & 'C:\Program Files\PowerShell\7\pwsh.exe' -NoProfile -ExecutionPolicy Bypass -File C:\Lab\Task\inner.ps1
            Remove-Item C:\Lab\Task\inner.ps1, C:\Lab\Task\inner.json
        }
    }
}
```

**Check:** the output of GW02 lists two members with status `Live`, and
`(Invoke-Fabric GET gateways).value | Where-Object displayName -eq "$p-onprem-gateway"` returns the cluster with type
`OnPremises`. Keep its `id` as `$gatewayId`.

Automated by [Invoke-NestedHost.ps1](../../labs/nested/Invoke-NestedHost.ps1) `-Phase Gateway` with the cluster name,
application ID and administrator object ID in `-Data`, and the client secret and recovery key in `-Secret`.

## Step 16: SQL Server 2025 identity on the FCI

![Step 16](img/nested-step16.svg)

**Sets:**

- on both nodes, the managed identity configuration of `INST25` under
  `HKLM\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL17.INST25\MSSQLServer\FederatedAuthentication`: the node's Arc
  identity and tenant, the local Arc token endpoint, and the Entra endpoint values;
- read access on the Arc agent's `Tokens` folder for `ONPREM\svc-sql25` and `NT Service\MSSQL$INST25`, and their
  membership of the local group `Hybrid agent extension applications`;
- a restart of the `SQL Server (INST25)` role;
- Contributor on the workspace for the Arc identities of SQLN1 and SQLN2.

SQL Server 2025 publishes changes to OneLake with the primary managed identity of the instance. On a standalone server
the Arc portal sets it. Arc projects an FCI as one resource with role `FailoverClusterInstance`, and the update ends in
`Failed` there, so this step writes the same configuration by hand. The cluster checkpoints the instance's
`MSSQLServer` key and restores it on the new owner at failover. Mirroring kept working after failovers in both
directions, because SQL Server obtains its token from the local Arc agent, which issues it for the current node. The
[results](../../labs/nested/results.md#sql-server-2025-identity-on-an-fci) describe the behavior.

```powershell
$tenant = az account show --query tenantId -o tsv
$identity = @{}
foreach ($n in 'SQLN1', 'SQLN2') {
    $principal = az resource show -g $rg -n $n --resource-type Microsoft.HybridCompute/machines --query identity.principalId -o tsv
    $identity[$n] = @{ principal = $principal; client = (az ad sp show --id $principal --query appId -o tsv) }
}
Invoke-Host -Data @{ tenant = $tenant; clients = @{ SQLN1 = $identity.SQLN1.client; SQLN2 = $identity.SQLN2.client } } {
    $tenant = $Data.tenant
    foreach ($n in 'SQLN1', 'SQLN2') {
        $client = $Data.clients.$n
        Invoke-Vm $n {
            $key = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL17.INST25\MSSQLServer\FederatedAuthentication'
            [void](New-Item $key -Force:$false -ErrorAction SilentlyContinue)
            $values = [ordered]@{
                ArcServerSystemAssignedManagedIdentityClientId = $using:client
                ArcServerSystemAssignedManagedIdentityTenantId = $using:tenant
                PrimaryAADTenant = $using:tenant
                HIMDSEndpoint = 'http://localhost:40342/metadata/identity/oauth2/token'; HIMDSApiVersion = '2020-06-01'
                AuthenticationEndpoint = 'login.microsoftonline.com'; FederationMetadataEndpoint = 'login.windows.net'
                IssuerURL = 'https://sts.windows.net/'; STSURL = 'https://login.windows.net/'; OnBehalfOfAuthority = 'https://login.windows.net/'
                MsGraphEndPoint = 'graph.microsoft.com'; GraphAPIEndpoint = 'graph.windows.net'; AADGraphEndPoint = 'graph.windows.net'
                ServicePrincipalName = 'https://database.windows.net/'; ServicePrincipalNameNoSlash = 'https://database.windows.net'
            }
            foreach ($v in $values.Keys) { Set-ItemProperty $key -Name $v -Value $values[$v] }
            foreach ($account in "$using:netbios\svc-sql25", 'NT Service\MSSQL$INST25') {
                $null = icacls "$env:ProgramData\AzureConnectedMachineAgent\Tokens" /grant "${account}:(OI)(CI)R"
                net localgroup 'Hybrid agent extension applications' $account /add | Out-Null
            }
        }
    }
    Invoke-Vm SQLN1 {
        $null = Stop-ClusterGroup 'SQL Server (INST25)' -Wait 120; $null = Start-ClusterGroup 'SQL Server (INST25)' -Wait 180
    }
    Invoke-VmTask SQLN1 {
        $sql = [Data.SqlClient.SqlConnection]::new("Server=tcp:SQL25.$($Lab.domain),14332;Database=master;Integrated Security=True;Encrypt=True")
        $sql.Open(); $c = $sql.CreateCommand(); $c.CommandText = 'SELECT COUNT(*) FROM sys.dm_server_managed_identities'
        "managed identities: $($c.ExecuteScalar())"; $sql.Dispose()
    }
}
foreach ($n in 'SQLN1', 'SQLN2') {
    Invoke-Fabric POST "workspaces/$workspaceId/roleAssignments" @{
        principal = @{ id = $identity[$n].principal; type = 'ServicePrincipal' }; role = 'Contributor' } | Out-Null
}
```

**Check:** the output reports `managed identities: 1`, and
`(Invoke-Fabric GET "workspaces/$workspaceId/roleAssignments").value` lists both node identities as `Contributor`.

There is no script for this step: the lab applied it by hand on both nodes. The registry values match those the
SQL Server extension writes on a standalone Arc-enabled instance.

## Step 17: Gateway connections and mirrors

![Step 17](img/nested-step17.svg)

**Creates:**

- two SQL connections through the gateway cluster, to `SQL22.onprem.test,14331` and `SQL25.onprem.test,14332`, with
  the `fabric_reader` credentials and `Encrypted`. The members resolve the names through the domain DNS and validate
  the CA certificate;
- the mirrored databases `NestedFci22` (source type `MSSQL`) and `NestedFci25` (source type `SqlServer2025`), each
  for `dbo.Orders` and `dbo.LoadEvents`; mirroring is then started.

Credentials for an on-premises gateway are encrypted separately for each member with the member's public key. An
RSA-OAEP-SHA256 envelope wraps an AES-256-CBC key and an HMAC-SHA256 key. Fabric validates the source version against
the source type, and `MSSQL` covers SQL Server 2016 to 2022 only.

```powershell
$gatewayId = '<gateway-cluster-id>'           # from step 15
function Join-Bytes([byte[][]]$Arrays) {
    $out = [byte[]]::new(($Arrays | Measure-Object Length -Sum).Sum); $o = 0
    foreach ($a in $Arrays) { [Array]::Copy($a, 0, $out, $o, $a.Length); $o += $a.Length }
    $out
}
function Protect-GatewayCredential($PublicKey, [string]$Json) {
    $aesKey = [byte[]]::new(32); $iv = [byte[]]::new(16); $signKey = [byte[]]::new(64)
    foreach ($b in $aesKey, $iv, $signKey) { [Security.Cryptography.RandomNumberGenerator]::Fill($b) }
    $aes = [Security.Cryptography.Aes]::Create(); $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'; $aes.Key = $aesKey; $aes.IV = $iv
    $plain = [Text.Encoding]::UTF8.GetBytes($Json)
    $cipher = $aes.CreateEncryptor().TransformFinalBlock($plain, 0, $plain.Length)
    $alg = [byte[]](0, 0)
    $signature = [Security.Cryptography.HMACSHA256]::new($signKey).ComputeHash((Join-Bytes @($alg, $iv, $cipher)))
    $rsa = [Security.Cryptography.RSA]::Create()
    $rsa.ImportParameters([Security.Cryptography.RSAParameters]@{
        Modulus = [Convert]::FromBase64String($PublicKey.modulus); Exponent = [Convert]::FromBase64String($PublicKey.exponent) })
    $keys = $rsa.Encrypt((Join-Bytes @([byte[]](0, 1), $aesKey, $signKey)), [Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
    [Convert]::ToBase64String($keys) + [Convert]::ToBase64String((Join-Bytes @($alg, $signature, $iv, $cipher)))
}
$members = (Invoke-Fabric GET "gateways/$gatewayId/members").value
$credential = @{ credentialData = @(@{ name = 'username'; value = 'fabric_reader' }, @{ name = 'password'; value = $Lab.mirror }) } |
    ConvertTo-Json -Compress
foreach ($k in '22', '25') {
    $server = "SQL$k.onprem.test,$(@{ '22' = 14331; '25' = 14332 }[$k])"
    $connection = Invoke-Fabric POST connections @{
        connectivityType = 'OnPremisesGateway'; gatewayId = $gatewayId
        displayName = "$p nested FCI SQL$k ($server)"; privacyLevel = 'Organizational'
        connectionDetails = @{ type = 'SQL'; creationMethod = 'SQL'; parameters = @(
            @{ dataType = 'Text'; name = 'server'; value = $server }
            @{ dataType = 'Text'; name = 'database'; value = 'FciMirrorLab' }) }
        credentialDetails = @{ connectionEncryption = 'Encrypted'; skipTestConnection = $false; singleSignOnType = 'None'
            credentials = @{ credentialType = 'Basic'; values = @($members | ForEach-Object {
                @{ gatewayId = $_.id; encryptedCredentials = Protect-GatewayCredential $_.publicKey $credential } }) } }
    }
    $mirroring = @{ properties = @{
        source = @{ type = $(if ($k -eq '25') { 'SqlServer2025' } else { 'MSSQL' })
                    typeProperties = @{ connection = $connection.id; database = 'FciMirrorLab' } }
        target = @{ type = 'MountedRelationalDatabase'; typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' } }
        mountedTables = @('Orders', 'LoadEvents' | ForEach-Object {
            @{ source = @{ typeProperties = @{ schemaName = 'dbo'; tableName = $_ } } } })
    } }
    $mirror = Invoke-Fabric POST "workspaces/$workspaceId/mirroredDatabases" @{
        displayName = "NestedFci$k"; definition = @{ parts = @(ConvertTo-InlinePart 'mirroring.json' $mirroring) } }
    Invoke-Fabric POST "workspaces/$workspaceId/mirroredDatabases/$($mirror.id)/startMirroring" | Out-Null
}
```

**Check:** the connection test runs when each connection is created, so a TLS or name error stops the step at that
point. `getMirroringStatus` on both mirrors returns `Running`, and `getTablesMirroringStatus` reports both tables as
`Replicating`.

Automated by [New-NestedMirror.ps1](../../labs/nested/New-NestedMirror.ps1) `-Instance 22` and `-Instance 25`.

## Shut down

Deallocate the host. The guests shut down with it and start automatically with the host, DC01 included, so only one
VM needs to be started:

```powershell
az vm deallocate -g $rg -n $hostVm
az vm start -g $rg -n $hostVm
```

The Fabric capacity is shared with the FCI lab; see [Shut down and restart](README.md#shut-down-and-restart).
