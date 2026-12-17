# SQL Server to Fabric Mirroring Lab

These labs replicate SQL Server 2022 and SQL Server 2025 into Microsoft Fabric with native SQL Server mirroring, through a Fabric VNet data gateway or an on-premises data gateway, and measure how quickly committed transactions become available for analytics. The focus is a two-node SQL Server failover cluster instance (FCI), a configuration that the [Fabric mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations) list as unsupported.

![Five labs with the same workload: standalone baseline, FCI on Azure VMs, availability group, stress on the smallest sizes, and on-premises-like FCIs on nested Hyper-V](docs/labs-overview.svg)

## Key result: mirroring worked on the FCI throughout every test

In every FCI test, under light and heavy load, through planned role moves, abrupt node losses and resource exhaustion, the Fabric mirror stayed `Running`, was never reseeded, and the run ended with exact parity between SQL Server and Fabric (row counts, ID sums and amount sums).

![Fault coverage on the FCI across the labs: every fault ended with the same mirror, no reseed and exact parity](docs/fci-test-coverage.svg)

The amber markers show where the mirror held but data waited for the fault to end: the saturated shared disk, and the outage of every gateway member with SQL Server 2022. The table links each test to its results.

| FCI test | Load | Client write outage | Results |
|---|---|---|---|
| Baseline | 10 operations/s | – | [native mirroring](labs/fci/native-mirror-results.md) |
| Planned role move | 10 operations/s | 14 s | [native mirroring](labs/fci/native-mirror-results.md) |
| Owner VM powered off without guest shutdown | 10 operations/s | 25 s | [native mirroring](labs/fci/native-mirror-results.md) |
| Sustained load, three 15-minute runs | 181–213 transactions/s, up to 9,000 row changes/s | – | [stress](labs/stress/stress-results.md#sustained-load) |
| Planned role move under load | 143 transactions/s | 54 s | [stress](labs/stress/stress-results.md#planned-failover) |
| Each node lost once, 30 minutes of load | 147 transactions/s | 64 s | [stress](labs/stress/stress-results.md#primary-vm-lost) |
| Three role moves 3 minutes apart | 177 transactions/s | 28 s | [stress](labs/stress/stress-results.md#repeated-failovers) |
| Shared disk saturated by CDC change-table reads | Throughput fell to 1–12 transactions/s | – | [stress](labs/stress/stress-results.md#first-fci-attempt-the-shared-disk-saturated-before-any-fault) |
| Cleanup of 60 million CDC change rows while mirroring | – | – | [stress](labs/stress/stress-results.md#cleaning-the-change-tables) |
| Gateway scaled to three members on an F2, capacity throttled | 157 transactions/s | – | [stress](labs/stress/stress-results.md#gateway-scaling) |
| On-premises-like servers (Hyper-V guests, iSCSI SAN, no load balancer), SQL Server 2022 and 2025: planned move, node power-off, network loss | 10 operations/s per FCI | 29 s and 27 s | [nested](labs/nested/results.md#test-1-failovers-without-a-load-balancer) |
| Storage path lost, then the SAN powered off for 90 s | 10 operations/s per FCI | 100 s | [nested](labs/nested/results.md#test-2-storage) |
| One, then both on-premises data gateway members stopped | 10 operations/s per FCI | – | [nested](labs/nested/results.md#test-7-gateway-members) |
| SQL Server 2025 node identities without any workspace role | 10 operations/s | – | [nested](labs/nested/results.md#test-3-fabric-permissions-of-the-node-identities-sql-server-2025) |

After a role move or a node loss, SQL Server Agent restarted CDC capture on the new owner, and Fabric reconnected to the same instance address and resumed from its CDC position. The stress runs used the smallest practical sizes: `Standard_D2s_v5` nodes, a P15 shared disk and an F2 capacity. In the nested lab the SQL Server 2025 FCI behaved the same way with its change feed, and kept publishing while both gateway members were down.

What a production design on an FCI has to plan for:

- **Support.** The configuration remains outside Microsoft's support statement; a production decision needs a written position from Microsoft.
- **Shared-disk I/O.** Fabric reads the CDC change tables by key. With the default three-day CDC retention those tables grew to 60 million rows, and the uncached shared disk saturated. Keep CDC retention short and size the shared disk for these reads plus the log writes.
- **Gateway capacity.** Each VNet data gateway member consumes 4 CU; size the Fabric capacity for the gateway plus the analytical queries.
- **Connection encryption.** On the Azure VM labs, with the instance's self-signed certificate, encrypted connections failed and the labs mirrored over an unencrypted private link. The nested lab gave each FCI network name a certificate from the domain CA, the gateway members trusted that root, and both mirrors ran encrypted with certificate validation. Install such a certificate on both nodes and use encryption.
- **Gateway monitoring.** With SQL Server 2022, replication stops while every gateway member is down and the mirror status still shows `Running`. Run at least two gateway members and alert on `lastSyncDateTime` falling behind.
- **SQL Server 2025 identity.** Arc doesn't configure the managed identity on an FCI; the [nested results](labs/nested/results.md#sql-server-2025-identity-on-an-fci) describe the manual setup on each node.

The FCI, AG and stress labs ran on Azure VMs with a VNet data gateway. [Carrying the FCI result on-premises](labs/fci/on-premises-validation.md) lists what an on-premises installation adds (gateway path over ExpressRoute, VPN or the on-premises data gateway, firewall and proxy, multi-subnet DNS, enterprise TLS, schema changes, patching) and the lab upgrades and pilot criteria that cover it. The [nested lab](labs/nested/README.md) reproduces on-premises-like servers on Hyper-V guests: an iSCSI SAN with MPIO, a single-subnet FCI without a load balancer, an on-premises data gateway cluster, and a SQL Server 2025 FCI connected to Azure Arc. Its [results](labs/nested/results.md) include the manual identity setup that SQL Server 2025 needs on an FCI.

### Supported alternative: Open Mirroring with a CDC publisher

Fabric Open Mirroring accepts change files from any publisher, so it is supported for an FCI source. The lab includes a [Rust CDC publisher](labs/fci/publisher-rs/README.md) that reads the CDC change tables through the FCI virtual name and writes ordered, crash-safe files to the landing zone. On the same FCI it loaded 21 million rows while writers ran and kept one Open Mirroring item with exact parity through role moves, node loss, process kills at every publication step, a OneLake outage, DDL, a CDC retention gap, a stopped capture job, capacity pauses and a full lab shutdown. Under the sustained stress load of the native runs, about 200 transactions per second, it brought `LoadEvents` to the SQL analytics endpoint in 31 s at the median and 117 s at the 95th percentile, against 145–160 s and 270–297 s for native mirroring, and halved SQL Server CPU. Planned moves, the loss of the owner VM and three moves in a row under the same load left no `Orders` backlog, against 11–30 minutes of drain with native mirroring. These runs also showed the SQL analytics endpoint falling minutes behind the mirrored tables; the publisher now requests the endpoint's metadata refresh after each Fabric sync, which brought that lag to about 3 seconds at the median. The [publisher results](labs/fci/publisher-results.md) give the details and the [requirements](labs/fci/publisher-requirements.md#implementation-status) list what a production publisher still needs.

## Labs

| Lab | Topology | Purpose | Documentation |
|---|---|---|---|
| Standalone | One SQL Server 2022 VM | Base network path and latency of single transactions; deployment steps below | [Lab validation](RESULTS.md) |
| **FCI** | Two-node FCI on an Azure shared disk, domain controller with file share witness | Native mirroring through planned and unplanned failovers; Open Mirroring with a CDC publisher | [FCI lab](labs/fci/README.md), [native mirroring results](labs/fci/native-mirror-results.md), [partner compatibility](labs/fci/partner-compatibility.md), [publisher requirements](labs/fci/publisher-requirements.md), [Rust publisher](labs/fci/publisher-rs/README.md), [publisher results](labs/fci/publisher-results.md), [publisher development plan](labs/fci/publisher-development-plan.md), [on-premises validation](labs/fci/on-premises-validation.md), [nested lab design](labs/fci/nested-lab-design.md) |
| AG | Two-replica synchronous Always On availability group with listener | The same tests on the supported high-availability topology, for comparison | [AG lab](labs/ag/README.md), [results](labs/ag/native-mirror-results.md), [AG and FCI compared](docs/ag-vs-fci.md) |
| Stress | FCI and AG on the smallest instances | Heavy write load, repeated failovers, node loss and gateway scaling on both topologies | [Stress tests](labs/stress/README.md), [stress results](labs/stress/stress-results.md) |
| Nested | SQL Server 2022 and 2025 FCIs on Hyper-V guests in one Azure VM, with iSCSI SAN, domain, on-premises data gateway cluster and Azure Arc | On-premises-like servers: failovers without a load balancer, storage and SAN loss, gateway member loss, SQL Server 2025 identity on an FCI; AG of two FCIs mirrored from the secondary | [Nested lab](labs/nested/README.md), [nested results](labs/nested/results.md), [AG of two FCIs](labs/nested/ag-fci.md), [design](labs/fci/nested-lab-design.md) |

The [manual setup guides](docs/manual-setup/README.md) rebuild the infrastructure and databases of each lab step by step with Azure CLI, with a diagram that grows at every step: [standalone](docs/manual-setup/standalone.md), [FCI](docs/manual-setup/fci.md), [AG](docs/manual-setup/ag.md), [stress](docs/manual-setup/stress.md) and [nested](docs/manual-setup/nested.md).

The [topology comparison](docs/mirroring-topologies.md) summarizes the standalone, FCI, AG and nested topologies side by side, and [AG and FCI compared](docs/ag-vs-fci.md) explains how the two high-availability designs differ for CDC and mirroring. [Error 22902 when mirroring starts](docs/mirroring-cdc-permissions.md) explains why a login that passes the wizard can stop the mirror on SQL Server 2016–2022, and how to enable CDC without giving Fabric `sysadmin`. [Native mirroring from an AG secondary](docs/native-mirroring-from-ag-secondary.md) describes the setup and the internal path of a change when the gateway reads CDC from a readable secondary.

## Lab architectures

### FCI on Azure VMs

![Native Fabric mirroring from a SQL Server 2022 FCI through a VNet data gateway](docs/fci-native-mirror.svg)

Two nodes share an Azure shared disk, and an internal load balancer gives the instance a fixed address. The VNet data gateway connects to that address, so after a role move Fabric reconnects to the same endpoint and resumes from its CDC position. Details: [FCI lab](labs/fci/README.md), [results](labs/fci/native-mirror-results.md).

### Availability group for comparison

![Native Fabric mirroring from a SQL Server 2022 availability group through a VNet data gateway](docs/ag-native-mirror.svg)

Two synchronous replicas each hold a copy of the database, and the gateway connects to the listener. CDC capture runs only on the primary: a SQL Agent guard job on each replica keeps the capture and cleanup jobs active only where the database is primary. Details: [AG lab](labs/ag/README.md), [results](labs/ag/native-mirror-results.md), [AG and FCI compared](docs/ag-vs-fci.md).

### Stress on the smallest sizes

![Throughput, CDC capture lag and log use when the primary VM is powered off under load, FCI and AG](docs/stress-node-loss.svg)

The FCI and AG labs were rebuilt on `Standard_D2s_v5` nodes, a P15 disk and an F2 capacity, and driven at up to 213 transactions/s through failovers and node losses. Details: [stress tests](labs/stress/README.md), [results](labs/stress/stress-results.md).

### On-premises-like FCIs on nested Hyper-V

![Nested Hyper-V lab with a domain controller, an iSCSI SAN, a two-node cluster running a SQL Server 2022 FCI and a SQL Server 2025 FCI, and an on-premises data gateway cluster](docs/fci-nested-lab.svg)

The guests have no Azure agent, so Azure Arc and SQL Server treat them as on-premises machines. Each FCI address moves between the nodes by ARP without a load balancer, the shared disks come from an iSCSI target over two paths, and an on-premises data gateway cluster connects Fabric to both instances. Details: [nested lab](labs/nested/README.md), [results](labs/nested/results.md).

![SQL Server 2022 sends changes through the gateway; SQL Server 2025 publishes them to OneLake with the Arc identity of the owner node](docs/sql2022-vs-sql2025-data-path.svg)

The two versions reach Fabric by different paths. With SQL Server 2022 the gateway carries every change, so an outage of all gateway members stops replication while the mirror still reports `Running`. SQL Server 2025 publishes its change feed to the OneLake landing zone itself and kept publishing during the same outage.

![SQL Server 2025 FCI: the cluster restores the identity configuration on the new owner, and SQL Server publishes with the new owner's Arc identity](docs/fci-sql2025-identity.svg)

Arc doesn't configure the managed identity on an FCI. The lab set it in the registry on each node; after a failover SQL Server published with the identity of the new owner. Details: [SQL Server 2025 identity on an FCI](labs/nested/results.md#sql-server-2025-identity-on-an-fci).

### Availability group of two FCIs, mirrored from the secondary

![AG22 with two FCI replicas on a four-node cluster, the AGL22 listener, the gateway cluster, the CDC publisher and three Fabric items](docs/ag-fci-nested.svg)

Two SQL Server 2022 FCIs on the same four-node cluster form one availability group. Native mirroring through the listener, native mirroring pointed at the readable secondary, and the CDC publisher with read-only routing all delivered every change with exact parity, including at 40 operations/s through an AG failover and through a failback followed by a move of the secondary FCI. When the synchronous secondary copy failed, CDC capture on the primary stopped and every path stopped with it, while the mirror pointed at the secondary kept the status `Running`. Details: [AG of two FCIs](labs/nested/ag-fci.md). [Native mirroring from an AG secondary](docs/native-mirroring-from-ag-secondary.md) gives the setup steps with their obstacles and solutions and follows one change from the primary, through CDC, to Fabric.

## Standalone lab

The standalone lab deploys one SQL Server VM, the F2 capacity and a VNet data gateway, and sets the latency baseline for the other labs.

### Architecture

![Architecture: private SQL Server to Fabric Mirroring](docs/architecture.svg)

The VM simulates an on-premises SQL Server. The gateway runs in a dedicated delegated subnet in the same VNet, and the VM has no public IP. The gateway uses the lab VNet to reach SQL Server. The dashed arrow shows the separate [Microsoft-managed tunnel](https://learn.microsoft.com/en-us/data-integration/vnet/data-gateway-architecture) that carries replicated data to Fabric over the Azure backbone, without transit through the customer network or public internet. For a physical installation, place an [on-premises data gateway](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-install) on the source network, or use a VNet gateway with private routing to that network.

| Option | Role in this lab |
|---|---|
| [Native SQL Server Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server) | Continuously replicates inserts, updates, and deletes into readable OneLake tables. SQL Server 2022 uses CDC and is supported on Azure VMs. |
| [SQL Server CDC with Eventstream](https://learn.microsoft.com/en-us/fabric/real-time-intelligence/event-streams/add-source-sql-server-change-data-capture) | Consider when consumers need change events in Eventhouse. Reconstructing current table state adds work; measure this option separately if it fits the analytical requirement. |
| [Open Mirroring](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring) | Useful for sources without a suitable native connector; the publisher must package and deliver the changes. |

[Microsoft Learn](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server) lists support for native Fabric mirroring from SQL Server 2025 on Windows on-premises and excludes SQL Server 2025 running on an Azure VM from that mirroring support. SQL Server 2025 can still run on an Azure VM; the restriction applies to Fabric mirroring. This lab uses SQL Server 2022 because its CDC-based mirroring path supports Azure VMs. The Developer edition is licensed for development and testing.

### Deploy and test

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

[Manual setup: standalone](docs/manual-setup/standalone.md) gives the same deployment as individual Azure CLI commands.

The gateway subnet must be free and within the lab VNet. SQL is reachable only from that subnet on TCP 1433, enforced by the VM NSG and a Windows firewall rule. Azure VM Run Command and the VM-based analytics probe require outbound HTTPS and TCP 1433 to the appropriate Fabric endpoint, respectively. If the deployment uses a private subnet without outbound connectivity, provide approved explicit egress such as Azure NAT Gateway; inbound rules stay unchanged.

The source preparation enables SQL Server Agent and CDC with net changes on `FabricMirrorLab.dbo.Orders`, generates a dedicated mirrored-source login, grants database `CONNECT` and `SELECT`, and includes it in the capture instance's reader role. The gateway connection defaults to encrypted SQL transport. The opt-in `-AllowUnencryptedSql` is restricted to this isolated synthetic-data lab. Use trusted server TLS certificates for production.

In the Fabric workspace, open **MirroredOrders > Monitor replication**. Verify that `dbo.Orders` has completed its initial snapshot, reports `Replicating` without a table error, and appears in **SQL analytics endpoint > Tables** before running the Fabric benchmark. Run [`sql/analytical-query.sql`](sql/analytical-query.sql) against that endpoint to summarize the retained synthetic orders.

If reusing an earlier lab with CDC net changes disabled, stop replication from **MirroredOrders > Monitor replication**. On the local orchestration machine, run `.\scripts\Invoke-LabTest.ps1 -RepairNetChanges -GatewayCidr '10.0.1.0/28'`, then restart mirroring with the configured SQL transport option. Recreating the capture instance discards its CDC history, so reserve this procedure for the synthetic lab.

### Interpret latency

![Measurement: from commit acknowledgement to analytical visibility](docs/latency-measurement.svg)

The benchmark runs insert, update, and delete transitions on a distinct order, then inserts one retained order per cycle. It waits for each transition before issuing the next, so a delete can only pass after that row was observed in the target. It reports per-operation sample counts, p50 and p95 using the nearest-rank method, and the maximum. The timer starts when the workload receives the source commit acknowledgement and stops when the target query first observes the expected state. Polling, query time, and endpoint synchronization contribute to the measured latency.

Source mode probes the local CDC change table; its timings isolate the capture stage. Fabric mode measures analytical visibility and verifies final source and destination row counts and total amounts for the current run. Run the initial snapshot and a warm-up separately from steady-state measurements. Compare the same capacity SKU, polling interval, workload and endpoint settings between runs. Repeat short batches for larger samples; the Azure VM Run Command wrapper allows 20 minutes per batch. This serial latency probe does not establish a throughput ceiling or production SLA.

If Fabric latency is higher than required, first identify whether source CDC capture, table replication, or SQL endpoint visibility accounts for the lag. Check automatic [SQL analytics endpoint metadata sync](https://learn.microsoft.com/en-us/fabric/data-engineering/sql-analytics-endpoint-metadata-sync) in the workspace; benchmark before and after any change. Frequent forced refreshes change what the test measures.

On the lab VM, compare the default CDC capture interval with a one-second interval by repeating the Fabric benchmark with `-CdcPollingSeconds 1`. This uses [`sys.sp_cdc_change_job`](https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sys-sp-cdc-change-job-transact-sql) in `FabricMirrorLab` and restarts its capture job. Record source CPU and log activity before applying a shorter interval to a production workload. Restore the original interval using the same flag with the baseline value.

To assess eligibility for the preview metadata sync V2 migration on this lab's SQL analytics endpoint, run `.\scripts\Upgrade-FabricMetadataSync.ps1 -PreflightOnly`. After collecting a V1 baseline, run the script without the switch to upgrade the endpoint, then repeat the same benchmark. The script checks eligibility for the single lab table before making any change.

### Pause and resume

```powershell
.\scripts\Set-LabPower.ps1 -Action Stop
.\scripts\Set-LabPower.ps1 -Action Start
```

Stop deallocates the VM and suspends the F2 capacity. The VM disk, network, workspace and mirror are preserved; retained Azure resources can still incur charges. After resuming, confirm the mirror is running and the CDC backlog has cleared before benchmarking.

The [gateway consumes 4 CUs per active member](https://learn.microsoft.com/en-us/data-integration/vnet/data-gateway-business-model). F2 is suitable for a brief functional lab; for sustained use, measure utilization and throttling before choosing a capacity size.

Deployment IDs, endpoints and raw reports are written under the Git-ignored `private` directory. Windows encrypts exported credentials for the current Windows user and machine. Do not copy tokens or credentials into public documentation.

The architecture uses official [Azure](https://learn.microsoft.com/en-us/azure/architecture/icons/) and [Fabric](https://learn.microsoft.com/en-us/fabric/fundamentals/icons) icons under Microsoft's documentation and architectural-diagram terms.
