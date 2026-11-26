param([Parameter(Mandatory)][string]$GatewayCidr)

$ErrorActionPreference = 'Stop'
$root = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
$instance = (Get-ItemProperty "$root\Instance Names\SQL").MSSQLSERVER
if (!$instance) { throw 'The SQL Server default instance is missing.' }
$engine = "$root\$instance\MSSQLServer"
$tcp = "$engine\SuperSocketNetLib\Tcp"
$changed = $false
foreach ($setting in @(
    @{ Path = $engine; Name = 'LoginMode'; Value = 2 }
    @{ Path = $tcp; Name = 'Enabled'; Value = 1 }
    @{ Path = $tcp; Name = 'ListenOnAllIPs'; Value = 1 }
    @{ Path = "$tcp\IPAll"; Name = 'TcpPort'; Value = '1433' }
    @{ Path = "$tcp\IPAll"; Name = 'TcpDynamicPorts'; Value = '' }
)) {
    if ((Get-ItemPropertyValue $setting.Path -Name $setting.Name) -ne $setting.Value) {
        Set-ItemProperty @setting
        $changed = $true
    }
}
if ($changed) { Restart-Service MSSQLSERVER -Force }
$name = 'SqlFromFabricGateway'
$rule = Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue
if ($rule) {
    $rule | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress $GatewayCidr
} else {
    [void](New-NetFirewallRule -Name $name -DisplayName 'SQL from Fabric VNet gateway' `
        -Direction Inbound -Protocol TCP -LocalPort 1433 -RemoteAddress $GatewayCidr -Action Allow)
}
