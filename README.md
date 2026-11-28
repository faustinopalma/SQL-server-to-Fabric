# SQL Server to Fabric Mirroring Lab

Measure how quickly a committed SQL Server transaction becomes visible to an analytical query in Microsoft Fabric. The lab uses synthetic orders, native CDC-based mirroring, and a private network path.

See [lab validation](RESULTS.md) for measured results.

The [FCI lab](labs/fci/README.md) extends the test to a two-node SQL Server 2022 failover cluster instance, including planned and unplanned failovers; see its [results](labs/fci/native-mirror-results.md). The [AG lab](labs/ag/README.md) repeats the same tests on a two-replica Always On availability group; see its [results](labs/ag/native-mirror-results.md), [AG and FCI compared](docs/ag-vs-fci.md) and the [topology comparison](docs/mirroring-topologies.md). The [stress tests](labs/stress/README.md) push both topologies with a heavy write load, repeated failovers and node loss on the smallest instances; see the [stress results](labs/stress/stress-results.md).

## Architecture

![Architecture: private SQL Server to Fabric Mirroring](docs/architecture.svg)

The VM simulates an on-premises SQL Server. The gateway runs in a dedicated delegated subnet in the same VNet, and the VM has no public IP. The gateway uses the lab VNet to reach SQL Server. The dashed arrow shows the separate [Microsoft-managed tunnel](https://learn.microsoft.com/en-us/data-integration/vnet/data-gateway-architecture) that carries replicated data to Fabric over the Azure backbone, without transit through the customer network or public internet. For a physical installation, place an [on-premises data gateway](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-install) on the source network, or use a VNet gateway with private routing to that network.

| Option | Role in this lab |
|---|---|
| [Native SQL Server Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server) | Continuously replicates inserts, updates, and deletes into readable OneLake tables. SQL Server 2022 uses CDC and is supported on Azure VMs. |
| [SQL Server CDC with Eventstream](https://learn.microsoft.com/en-us/fabric/real-time-intelligence/event-streams/add-source-sql-server-change-data-capture) | Consider when consumers need change events in Eventhouse. Reconstructing current table state adds work; measure this option separately if it fits the analytical requirement. |
| [Open Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring) | Useful for sources without a suitable native connector; the publisher must package and deliver the changes. |

[Microsoft Learn](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server) lists support for native Fabric mirroring from SQL Server 2025 on Windows on-premises and excludes SQL Server 2025 running on an Azure VM from that mirroring support. SQL Server 2025 can still run on an Azure VM; the restriction applies to Fabric mirroring. This lab uses SQL Server 2022 because its CDC-based mirroring path supports Azure VMs. The Developer edition is licensed for development and testing.

## Deploy and test

Run the orchestration in PowerShell 7 on Windows with Azure CLI signed in to the intended subscription and Fabric tenant. Use a user with Azure permissions to deploy compute, network and Fabric resources, capacity administration rights, and permission to create Fabric items and a [VNet data gateway](https://learn.microsoft.com/en-us/data-integration/vnet/create-data-gateways). In the Fabric portal, verify the user can open Fabric before deploying. Register Azure resource providers `Microsoft.Compute`, `Microsoft.Network`, `Microsoft.Fabric`, and `Microsoft.PowerPlatform` in **Azure portal > Subscriptions > the lab subscription > Resource providers**.

Select a Fabric region with at least two unallocated CUs and a suitable available VM SKU. [Fabric quota](https://learn.microsoft.com/en-us/fabric/enterprise/fabric-quotas) is regional; checking a VM family's vCPU quota does not guarantee SKU allocation.

```powershell
$rg = '<lab-resource-group>'
$region = 'swedencentral'
$capacity = '<globally-unique-lowercase-capacity-name>'
$workspace = '<unique-workspace-display-name>'

.\scripts\New-SourceVm.ps1 -ResourceGroup $rg -Location $region -VmName '<sql-vm-name>'
.\scripts\New-FabricCapacity.ps1 -ResourceGroup $rg -Location $region -Name $capacity
.\scripts\New-FabricWorkspace.ps1 -DisplayName $workspace
.\scripts\New-FabricGateway.ps1 -DisplayName "$workspace gateway" -GatewayCidr '10.0.1.0/28'
.\scripts\Invoke-LabTest.ps1 -Cycles 3 -GatewayCidr '10.0.1.0/28'
.\scripts\New-FabricMirror.ps1 -DisplayName 'MirroredOrders'
.\scripts\Invoke-LabTest.ps1 -Cycles 3 -Fabric
```

The gateway subnet must be free and within the lab VNet. SQL is reachable only from that subnet on TCP 1433, enforced by the VM NSG and a Windows firewall rule. Azure VM Run Command and the VM-based analytics probe require outbound HTTPS and TCP 1433 to the appropriate Fabric endpoint, respectively. If the deployment uses a private subnet without outbound connectivity, provide approved explicit egress such as Azure NAT Gateway; inbound rules stay unchanged.

The source preparation enables SQL Server Agent and CDC with net changes on `FabricMirrorLab.dbo.Orders`, generates a dedicated mirrored-source login, grants database `CONNECT` and `SELECT`, and includes it in the capture instance's reader role. The gateway connection defaults to encrypted SQL transport. The opt-in `-AllowUnencryptedSql` is restricted to this isolated synthetic-data lab. Use trusted server TLS certificates for production.

In the Fabric workspace, open **MirroredOrders > Monitor replication**. Verify that `dbo.Orders` has completed its initial snapshot, reports `Replicating` without a table error, and appears in **SQL analytics endpoint > Tables** before running the Fabric benchmark. Run [`sql/analytical-query.sql`](sql/analytical-query.sql) against that endpoint to summarize the retained synthetic orders.

If reusing an earlier lab with CDC net changes disabled, stop replication from **MirroredOrders > Monitor replication**. On the local orchestration machine, run `.\scripts\Invoke-LabTest.ps1 -RepairNetChanges -GatewayCidr '10.0.1.0/28'`, then restart mirroring with the configured SQL transport option. Recreating the capture instance discards its CDC history, so reserve this procedure for the synthetic lab.

## Interpret latency

![Measurement: from commit acknowledgement to analytical visibility](docs/latency-measurement.svg)

The benchmark runs insert, update, and delete transitions on a distinct order, then inserts one retained order per cycle. It waits for each transition before issuing the next, so a delete can only pass after that row was observed in the target. It reports per-operation sample counts, p50 and p95 using the nearest-rank method, and the maximum. The timer starts when the workload receives the source commit acknowledgement and stops when the target query first observes the expected state. Polling, query time, and endpoint synchronization contribute to the measured latency.

Source mode probes the local CDC change table; its timings isolate the capture stage. Fabric mode measures analytical visibility and verifies final source and destination row counts and total amounts for the current run. Run the initial snapshot and a warm-up separately from steady-state measurements. Compare the same capacity SKU, polling interval, workload and endpoint settings between runs. Repeat short batches for larger samples; the Azure VM Run Command wrapper allows 20 minutes per batch. This serial latency probe does not establish a throughput ceiling or production SLA.

If Fabric latency is higher than required, first identify whether source CDC capture, table replication, or SQL endpoint visibility accounts for the lag. Check automatic [SQL analytics endpoint metadata sync](https://learn.microsoft.com/en-us/fabric/data-engineering/sql-analytics-endpoint-metadata-sync) in the workspace; benchmark before and after any change. Frequent forced refreshes change what the test measures.

On the lab VM, compare the default CDC capture interval with a one-second interval by repeating the Fabric benchmark with `-CdcPollingSeconds 1`. This uses [`sys.sp_cdc_change_job`](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sys-sp-cdc-change-job-transact-sql) in `FabricMirrorLab` and restarts its capture job. Record source CPU and log activity before applying a shorter interval to a production workload. Restore the original interval using the same flag with the baseline value.

To assess eligibility for the preview metadata sync V2 migration on this lab's SQL analytics endpoint, run `.\scripts\Upgrade-FabricMetadataSync.ps1 -PreflightOnly`. After collecting a V1 baseline, run the script without the switch to upgrade the endpoint, then repeat the same benchmark. The script checks eligibility for the single lab table before making any change.

## Pause and resume

```powershell
.\scripts\Set-LabPower.ps1 -Action Stop
.\scripts\Set-LabPower.ps1 -Action Start
```

Stop deallocates the VM and suspends the F2 capacity. The VM disk, network, workspace and mirror are preserved; retained Azure resources can still incur charges. After resuming, confirm the mirror is running and the CDC backlog has cleared before benchmarking.

The [gateway consumes 4 CUs per active member](https://learn.microsoft.com/en-us/data-integration/vnet/data-gateway-business-model). F2 is suitable for a brief functional lab; for sustained use, measure utilization and throttling before choosing a capacity size.

Deployment IDs, endpoints and raw reports are written under the Git-ignored `private` directory. Windows encrypts exported credentials for the current Windows user and machine. Do not copy tokens or credentials into public documentation.

The architecture uses official [Azure](https://learn.microsoft.com/en-us/azure/architecture/icons/) and [Fabric](https://learn.microsoft.com/en-us/fabric/fundamentals/icons) icons under Microsoft's documentation and architectural-diagram terms.
