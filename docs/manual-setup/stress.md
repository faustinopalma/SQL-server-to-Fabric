# Manual setup: stress test environment

This guide prepares the [FCI](fci.md) and [AG](ag.md) labs for the stress tests: sizes, database disks, recovery
model and log backups, the stress procedures, CDC retention, the optional gateway scale-out and the load client.
Running the scenarios is described in the [stress lab README](../../labs/stress/README.md#run). Read
[the conventions and helpers](README.md) first and define the helper functions in the session.

```powershell
$p = 'fmfci'; $rg = "$p-fci-rg"; $dc = "$p-dc"; $domain = "$p.test"; $nb = $p.ToUpperInvariant()
$admin = 'fcilabadmin'; $adminPassword = '<password>'
$fci = "tcp:$p-sql.$domain,1433"; $fciDb = 'FciMirrorLab'
$agListener = "tcp:$p-aglsn.$domain,1433"; $agReplicas = "$p-ag1", "$p-ag2"; $agDb = 'AgMirrorLab'
$capacityId = '<capacity-resource-id>'; $gatewayId = '<gateway-id>'
```

All SQL commands in this guide run on the domain controller as the domain administrator, which is sysadmin on every
instance and can reach them on TCP 1433.

## Step 1: Baseline: FCI and AG labs on the smallest sizes

![Step 1](img/stress-step01.svg)

**Uses:** the FCI lab (FCI guide, steps 1 to 13) and the AG lab (AG guide, steps 1 to 10), with both mirrors running
in the same workspace and through the same VNet data gateway. The SQL VMs are Standard_D2s_v5 (2 vCPU, 8 GiB), the
smallest non-burstable size, and the capacity is F2.

```powershell
foreach ($vm in "$p-s1", "$p-s2", $agReplicas) {
    az vm show -g $rg -n $vm --query '{vm:name, size:hardwareProfile.vmSize}' -o tsv
}
az rest --method get --url "https://management.azure.com$capacityId`?api-version=2023-11-01" `
    --query '{sku:sku.name, state:properties.state}'
```

**Check:** every VM reports `Standard_D2s_v5`, and the capacity reports `F2` and `Active`. To change the SKU, send
`az rest --method patch` with `{"sku":{"name":"F2","tier":"Fabric"}}` to the same URL.

## Step 2: Premium SSD P15 for the database files

![Step 2](img/stress-step02.svg)

**Sets:** Premium SSD P15 for every disk that holds the lab databases. The FCI shared disk is already a 256 GB
Premium SSD, which is P15 (1,100 IOPS, 125 MBps); shared disks have no bursting and no host caching. The AG replicas
keep data and log on their 127 GB OS disk: the step converts it to Premium SSD and raises its performance tier to
P15, while it keeps ReadWrite host caching and on-demand bursting. Both changes need the VM deallocated.

```powershell
foreach ($vm in $agReplicas) {
    az vm deallocate -g $rg -n $vm -o none
    $disk = az vm show -g $rg -n $vm --query storageProfile.osDisk.managedDisk.id -o tsv
    az disk update --ids $disk --sku Premium_LRS -o none
    az disk update --ids $disk --set tier=P15 -o none
}
foreach ($vm in $agReplicas) { az vm start -g $rg -n $vm --no-wait -o none }
```

**Check:** `az disk list -g $rg --query '[].{name:name, sku:sku.name, tier:tier}' -o table` shows `Premium_LRS`
and `P15` for the shared disk and both AG OS disks. Governance automation in some tenants changes the SKU of disks
attached to deallocated VMs; [Invoke-StressTest.ps1](../../labs/stress/Invoke-StressTest.ps1) repeats this check
before every run.

## Step 3: Full recovery and log backup job

![Step 3](img/stress-step03.svg)

**Sets:** full recovery for the lab database and a base backup, which starts the log chain. **Creates** the SQL
Server Agent job `StressLab log backup`, which backs up the log every minute on the instance that hosts the writable
database. The backups go to `NUL`: the log grows and truncates as in production without storing files. On the AG the
job exists on both replicas and does nothing on the secondary.

[log-backup-job.sql](../../labs/stress/log-backup-job.sql) runs in `master` and reads the database name from `@Db`.

```powershell
$logBackup = Get-FileText labs/stress/log-backup-job.sql
Invoke-GuestAsDomainAdmin $rg $dc "$nb\$admin" $adminPassword @"
`$sql = $logBackup
Invoke-Sql '$fci' ("DECLARE @Db sysname = N'$fciDb';`n" + `$sql)
foreach (`$replica in '$($agReplicas -join "','")') {
    Invoke-Sql "tcp:`$replica.$domain,1433" ("DECLARE @Db sysname = N'$agDb';`n" + `$sql)
}
"@
```

**Check:** each output row shows `RecoveryModel = FULL`; `LogChain = 1` on the FCI and on the AG primary.

## Step 4: Stress procedures

![Step 4](img/stress-step04.svg)

**Creates,** in each lab database, the procedures from [stress.sql](../../labs/stress/stress.sql):
`dbo.ApplyOrderBatch`, the unit of work of the load (insert a block of orders, update the previous block, delete part
of an older block, insert one `dbo.LoadEvents` row, with an operation GUID for idempotent retries), and
`dbo.ApplyLargeUpdate`, which updates a whole order range in one transaction. On the AG the procedures are created
through the listener and reach the secondary through the availability group.

```powershell
$stress = Get-FileText labs/stress/stress.sql
Invoke-GuestAsDomainAdmin $rg $dc "$nb\$admin" $adminPassword @"
`$sql = $stress
Invoke-Sql '$fci' `$sql -Database $fciDb
Invoke-Sql '$agListener' `$sql -Database $agDb
foreach (`$target in @(@('$fci', '$fciDb'), @('$agListener', '$agDb'))) {
    Invoke-Sql `$target[0] -Database `$target[1] ``
        "SELECT DB_NAME() AS db, name FROM sys.procedures WHERE name IN (N'ApplyOrderBatch', N'ApplyLargeUpdate')"
}
"@
```

**Check:** both databases list the two procedures.

Steps 3 and 4 are automated by the `StressSetup` phase of [Invoke-FciGuest.ps1](../../labs/fci/Invoke-FciGuest.ps1)
and [Invoke-AgGuest.ps1](../../labs/ag/Invoke-AgGuest.ps1), which run the `Setup` action of
[StressGuest.ps1](../../labs/stress/StressGuest.ps1).

## Step 5: CDC change table retention

![Step 5](img/stress-step05.svg)

**Sets:** how much CDC history each lab database keeps. Under sustained load the change tables grow by millions of
rows per hour, and their indexes compete with the load for memory and disk. [cdc-cleanup.sql](../../labs/stress/cdc-cleanup.sql)
removes change rows older than `@KeepMinutes` from every capture instance and leaves the retention of the CDC cleanup
job unchanged.

Rows below the new low-water mark are no longer available to the mirror. Run the script only when Fabric has applied
every earlier change, and keep more minutes than the longest mirroring interruption to tolerate. The deletes commit in
batches, so a run that hits the command timeout can be repeated.

```powershell
$cleanup = Get-FileText labs/stress/cdc-cleanup.sql
Invoke-GuestAsDomainAdmin $rg $dc "$nb\$admin" $adminPassword @"
`$sql = "DECLARE @KeepMinutes int = 60;`n" + ($cleanup)
Invoke-Sql '$fci' `$sql -Database $fciDb
Invoke-Sql '$agListener' `$sql -Database $agDb
"@
```

**Check:** each database returns a `before` and an `after` row with fewer change rows after the cleanup.

Automated by the `CdcCleanup` phase of [Invoke-FciGuest.ps1](../../labs/fci/Invoke-FciGuest.ps1) and
[Invoke-AgGuest.ps1](../../labs/ag/Invoke-AgGuest.ps1) (`-KeepMinutes 60`).

## Step 6: Gateway scale-out (optional)

![Step 6](img/stress-step06.svg)

**Sets:** the number of members of the VNet data gateway, from one to three, for the gateway-scaling run. Each member
consumes 4 CU, so on an F2 the capacity starts throttling within minutes; set the count back to 1 after the run.

```powershell
Invoke-Fabric PATCH "gateways/$gatewayId" @{ type = 'VirtualNetwork'; numberOfMemberGateways = 3 } | Out-Null
Invoke-Fabric GET "gateways/$gatewayId" | Select-Object displayName, numberOfMemberGateways
# After the run
Invoke-Fabric PATCH "gateways/$gatewayId" @{ type = 'VirtualNetwork'; numberOfMemberGateways = 1 } | Out-Null
```

**Check:** the gateway reports `numberOfMemberGateways = 3`. If throttling persists after the scale-in, pause and
resume the capacity to clear the overage (see [Shut down and restart](README.md#shut-down-and-restart)).

## Step 7: Load client on the domain controller

![Step 7](img/stress-step07.svg)

**Creates:** the folder `C:\StressLab` on the domain controller with the load client source
[StressLoad.cs](../../labs/stress/StressLoad.cs), a multithreaded .NET client that calls `dbo.ApplyOrderBatch` from
several streams, closed-loop or paced, retries transient errors with the same operation GUID, and records latency
and server metrics every 5 seconds. The client is compiled in memory with `Add-Type` each time it runs; the step
checks that it compiles. It runs on the DC because the DC sits in the same subnet and has spare CPU.

```powershell
$client = Get-FileText labs/stress/StressLoad.cs
Invoke-Guest $rg $dc @"
New-Item C:\StressLab -ItemType Directory -Force | Out-Null
[IO.File]::WriteAllText('C:\StressLab\StressLoad.cs', $client)
Add-Type -Path C:\StressLab\StressLoad.cs -ReferencedAssemblies System.Data, System.Core, System.Xml
[StressLab.Runner].FullName
"@
```

**Check:** the output is `StressLab.Runner`.

[Invoke-StressTest.ps1](../../labs/stress/Invoke-StressTest.ps1) passes the client source with each run, so the copy
on the DC serves manual runs only.
