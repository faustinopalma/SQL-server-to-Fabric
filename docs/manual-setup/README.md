# Manual setup guides

These guides rebuild each lab by hand with the Azure CLI and the Fabric REST API. They cover the infrastructure and
the database configuration up to a running mirror; the test procedures stay in each lab README. Every step states
what it creates, shows the commands, gives a short check and links to the script that automates the same step.

| Guide | Builds | Steps |
|---|---|---|
| [Standalone SQL Server VM](standalone.md) | One SQL Server 2022 VM, F2 capacity, workspace, VNet data gateway, native mirror | 6 |
| [SQL Server FCI](fci.md) | Two-node failover cluster instance on an Azure shared disk, domain controller, native mirror, Open Mirroring publisher | 14 |
| [Always On availability group](ag.md) | Two-replica availability group with a listener, added to the FCI lab network and domain | 10 |
| [Stress configuration](stress.md) | Disk tier, log backups, stress procedures and CDC retention on the FCI and AG labs | 7 |
| [Nested on-premises simulation](nested.md) | Hyper-V host with a domain, an iSCSI SAN, SQL Server 2022 and 2025 FCIs, Azure Arc and an on-premises gateway cluster | 17 |

## Diagram legend

Each step has a diagram of the lab as it stands after that step.

- **Orange outline and numbered badge**: resource created in this step.
- **Orange bold text**: setting added in this step to an existing resource.
- **Grey**: resource that belongs to a prerequisite lab.
- Resources from later steps are hidden, so the last diagram of each guide shows the complete lab.

## Tools

- PowerShell 7 on the workstation, Azure CLI 2.60 or later, signed in with `az login` to the subscription and tenant
  that hold the Fabric capacity.
- An account that is a Fabric capacity administrator and can create workspaces, gateways and connections.
- The repository cloned locally; the commands run from its root folder.

## Conventions

- `$p` is a short lowercase prefix that makes the resource names unique, for example `fmfci`. Names in the diagrams
  use the example prefixes `fmfci` (FCI, AG and stress labs) and `fmnst` (nested lab).
- Values in angle brackets, such as `<subscription-id>` or `<password>`, are placeholders. Keep the real values
  outside the repository; the automation scripts read them from the git-ignored `private\` folder.
- The address plans in the guides are the ones the labs used. Any private range works if the subnets keep the same
  roles.
- Guest configuration runs inside the VMs through Azure VM Run Command, so the VMs need no public IP address and no
  RDP access.

## Common helpers

Define these functions once per PowerShell session. All guides use them.

```powershell
$sub = az account show --query id -o tsv

# Fabric REST call with an Azure CLI token. Long-running operations (HTTP 202) are polled until they finish.
function Invoke-Fabric([string]$Method, [string]$Path, $Body) {
    $token = az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv
    $request = @{ Method = $Method; Uri = "https://api.fabric.microsoft.com/v1/$Path"
                  Headers = @{ Authorization = "Bearer $token" }; UseBasicParsing = $true }
    if ($null -ne $Body) { $request.ContentType = 'application/json'; $request.Body = $Body | ConvertTo-Json -Depth 20 }
    $response = Invoke-WebRequest @request
    $operation = @($response.Headers['x-ms-operation-id'])[0]
    if ($response.StatusCode -eq 202 -and $operation) {
        do {
            Start-Sleep -Seconds 5
            $state = Invoke-RestMethod "https://api.fabric.microsoft.com/v1/operations/$operation" -Headers $request.Headers
        } while ($state.status -notin 'Succeeded', 'Failed', 'Canceled')
        if ($state.status -ne 'Succeeded') { throw "Fabric operation ended as $($state.status)." }
        return Invoke-RestMethod "https://api.fabric.microsoft.com/v1/operations/$operation/result" -Headers $request.Headers
    }
    if ($response.Content) { $response.Content | ConvertFrom-Json }
}

# Fabric item definitions carry their JSON payload as base64.
function ConvertTo-InlinePart([string]$Path, $Object) {
    @{ path = $Path; payloadType = 'InlineBase64'
       payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Object | ConvertTo-Json -Depth 20 -Compress))) }
}

# Guest-side T-SQL helper. Invoke-Guest prepends it to every guest script, so guest scripts can call Invoke-Sql.
$GuestPrelude = @'
$ErrorActionPreference = 'Stop'
function Invoke-Sql([string]$Server, [string]$Script, [string]$Database = 'master', [string]$User, [string]$Password,
                    [string]$App = 'LabSetup') {
    $auth = if ($User) { "User ID=$User;Password=$Password" } else { 'Integrated Security=True' }
    $connection = [System.Data.SqlClient.SqlConnection]::new("Server=$Server;Database=$Database;$auth;" +
        "Application Name=$App;Encrypt=True;TrustServerCertificate=True;Connect Timeout=30;Pooling=False")
    $connection.Open()
    try {
        foreach ($batch in ($Script -split '(?im)^\s*GO\s*$')) {
            if (!$batch.Trim()) { continue }
            $command = $connection.CreateCommand(); $command.CommandText = $batch; $command.CommandTimeout = 600
            $table = [Data.DataTable]::new(); $table.Load($command.ExecuteReader())
            if ($table.Columns.Count) { $table | Format-Table -AutoSize | Out-String -Width 200 }
        }
    } finally { $connection.Dispose() }
}
'@

# Runs a PowerShell script inside a VM as SYSTEM and prints its output.
function Invoke-Guest([string]$Rg, [string]$Vm, [string]$Script) {
    $file = New-TemporaryFile
    try {
        Set-Content $file ($GuestPrelude + "`n" + $Script) -Encoding UTF8
        az vm run-command invoke -g $Rg -n $Vm --command-id RunPowerShellScript --scripts "@$file" `
            --query 'value[].message' -o tsv
    } finally { Remove-Item $file }
}

# Embeds a repository file in a guest script as base64 text.
function Get-FileText([string]$Path) {
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path $Path)))
    "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64'))"
}
```

`Invoke-Guest` passes secrets in clear text inside the script. That is acceptable for a disposable lab; for a shared
environment use `az vm run-command create --protected-parameters`, which the automation scripts use.

Some domain steps need a full administrator token: Run Command `--run-as-user` receives a UAC-filtered token, which
`New-Cluster` and SQL Server Setup reject. The FCI and AG guides use this wrapper, which runs the script as an elevated
scheduled task under a domain account and returns its output:

```powershell
function Invoke-GuestAsDomainAdmin([string]$Rg, [string]$Vm, [string]$User, [string]$Password, [string]$Script) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($GuestPrelude + "`n" + $Script))
    Invoke-Guest $Rg $Vm @"
`$file = 'C:\Windows\Temp\lab-step.ps1'; `$log = 'C:\Windows\Temp\lab-step.log'
[IO.File]::WriteAllText(`$file, [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64')))
Remove-Item `$log -ErrorAction SilentlyContinue
`$action = New-ScheduledTaskAction -Execute powershell.exe ``
    -Argument "-NoProfile -ExecutionPolicy Bypass -Command & '`$file' *> '`$log'"
`$null = Register-ScheduledTask -TaskName LabStep -Action `$action -User '$User' -Password '$Password' -RunLevel Highest -Force
Start-ScheduledTask -TaskName LabStep
do { Start-Sleep -Seconds 5 } while ((Get-ScheduledTask -TaskName LabStep).State -eq 'Running')
Unregister-ScheduledTask -TaskName LabStep -Confirm:`$false
Remove-Item `$file
Get-Content `$log
"@
}
```

## Shut down and restart

Deallocate the VMs and suspend the capacity when the lab is idle:

```powershell
$rg = 'fabric-sql-lab-rg'; $capacityRg = 'fabric-sql-lab-rg'; $capacity = 'fabricsqllabf2'   # lab VMs and capacity
az vm deallocate --ids (az vm list -g $rg --query '[].id' -o tsv)
$capacityArmId = az resource show -g $capacityRg -n $capacity --resource-type Microsoft.Fabric/capacities --query id -o tsv
az rest --method post --url "https://management.azure.com$capacityArmId/suspend?api-version=2023-11-01"
```

Resume with `.../resume?api-version=2023-11-01` and `az vm start`. Start the domain controller first in the FCI, AG and
nested labs. [Set-LabPower.ps1](../../scripts/Set-LabPower.ps1) and [Set-FciPower.ps1](../../labs/fci/Set-FciPower.ps1)
automate the same sequence.
