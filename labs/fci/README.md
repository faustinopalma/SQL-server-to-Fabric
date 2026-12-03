# SQL Server FCI to Microsoft Fabric

This lab covers a two-node SQL Server 2022 Failover Cluster Instance (FCI) in a single site and two ways to replicate it into Fabric:

- **Native SQL Server mirroring through a VNet data gateway.** Microsoft documents FCIs as unsupported for this connector. The lab tested it anyway, including a planned role move and an abrupt node loss. See the [native mirroring results](native-mirror-results.md) and, for an on-premises FCI, [on-premises validation](on-premises-validation.md), the [nested lab design](nested-lab-design.md) and [results](../nested/results.md) for on-premises-like servers with SQL Server 2022 and 2025, and the [ExpressRoute lab design](expressroute-lab-design.md) for the network path.
- **Open Mirroring with an external CDC publisher.** This path is supported for any source that can write the landing-zone format. See [partner compatibility](partner-compatibility.md) for commercial publishers, [publisher requirements](publisher-requirements.md) for an enterprise-grade open-source publisher, and the [Rust publisher](publisher-rs/README.md) with its [test results](publisher-results.md) and [development plan](publisher-development-plan.md).

The [topology comparison](../../docs/mirroring-topologies.md) is background reading. Availability Group deployments and cross-site disaster recovery are outside the scope of this lab.

The reference workload is a multi-terabyte SQL Server 2022 Enterprise database serving a Windows business application and downstream BI. The lab uses SQL Server 2022 Developer and a small synthetic workload to exercise the FCI, the replication path and analytical queries. It does not estimate full-load duration, storage throughput, or recovery times for the reference workload.

## Architecture

![Native Fabric mirroring from a SQL Server 2022 FCI through a VNet data gateway](../../docs/fci-native-mirror.svg)

In Azure, the SQL virtual network name resolves to a private Standard Load Balancer IP. WSFC answers the load balancer probe on the node that owns the SQL role. All VMs have private NICs only. The isolated lab domain controller also hosts DNS and the file-share witness; production environments should place these services according to their own failure domains and access policies.

For the native path, the Fabric VNet data gateway runs in a delegated subnet of the same VNet and connects to the load balancer IP on TCP 1433. For Open Mirroring, the publisher connects to the same virtual name and writes over HTTPS to the OneLake landing zone. Neither path needs inbound access from the internet.

## Provision and configure

Run the orchestration in PowerShell 7 on Windows. Set `AZURE_CONFIG_DIR` to the authorized Azure CLI profile and sign in to the intended subscription. Deployment identifiers, credentials and results are written to the Git-ignored `private/fci-<prefix>/` folder.

[Manual setup: FCI](../../docs/manual-setup/fci.md) gives the same build as individual Azure CLI commands, with a diagram for each step.

Guest configuration runs through Azure managed Run Command (`Invoke-FciGuest.ps1`). Phases that need domain rights or an elevated token take `-DomainUser`; the wrapper then runs the phase as a scheduled task under the lab domain administrator, because Run Command's `runAsUser` receives a UAC-filtered token.

1. **Infrastructure.** Run `.\labs\fci\New-FciInfrastructure.ps1 -Prefix <prefix>`. It provisions a VNet, a domain controller VM, two SQL node VMs in an availability set, a managed shared disk attached to both nodes, and an internal load balancer. The default adds a NAT Gateway for egress; `-UseDefaultOutbound` skips it where policy blocks public IPs, as in the lab subscription. Nodes behind the internal load balancer then have no internet access.
2. **Domain.** With `Invoke-FciGuest.ps1 -Prefix <prefix>`, run `-HostRole DC -Phase Domain`, restart the DC, then run `-HostRole DC -Phase Accounts`. Run `-Phase Join` for `Node1` and `Node2`, then restart both nodes.
3. **Cluster.** Run `-HostRole Node1 -Phase Cluster -DomainUser`, followed by `-HostRole DC -Phase Witness`.
4. **Installation media.** Without egress, run `.\labs\fci\New-FciSqlMedia.ps1 -Prefix <prefix>`. It creates a temporary VM from the Marketplace SQL Server 2022 Developer image, which ships the signed setup folder. Run `-HostRole Media -Phase ShareMedia`, then `-Phase CopyMedia -DomainUser` for `Node1` and `Node2`; each node copies the media to `C:\FciLab\SqlMedia` and verifies size and signature. Remove the temporary VM with `New-FciSqlMedia.ps1 -Prefix <prefix> -Remove`.
5. **FCI.** Run `-HostRole Node1 -Phase Install -DomainUser`, which runs `Test-Cluster` before SQL Setup (Setup rule 3008 requires a validated cluster), and then `-HostRole Node2 -Phase AddNode -DomainUser`. If Setup requests a restart, restart the affected node before proceeding.
6. **Endpoint and database.** Run `-HostRole Node1 -Phase Endpoint -DomainUser` to configure the probe port. Run `-HostRole DC -Phase Initialize -DomainUser` to apply [source.sql](source.sql): the `FciMirrorLab` database, `dbo.Orders` and `dbo.LoadEvents` with CDC (capture polling 1 s), and the synthetic procedures. The phase also creates the dedicated SQL login for Fabric.
7. **Capacity.** Resume it with `.\labs\fci\Set-FciPower.ps1 -Prefix <prefix> -Action Start -CapacityOnly`.

### Native mirroring through the VNet data gateway

1. Run `-HostRole Node1 -Phase Firewall` and `-HostRole Node2 -Phase Firewall` to allow TCP 1433 from the gateway subnet.
2. Run `.\labs\fci\New-FciNativeMirror.ps1 -Prefix <prefix> -AllowUnencryptedSql`. It delegates the gateway subnet, creates the VNet data gateway, the SQL Server connection to the load balancer IP, and the mirrored database for `dbo.Orders` and `dbo.LoadEvents` (`-Tables` changes the list). `-AllowUnencryptedSql` sets the connection to `NotEncrypted`, because the encrypted connection failed against the self-signed SQL certificate; see the [results](native-mirror-results.md#connection-encryption).
3. Wait until both tables report `Replicating`, then run the failover tests below.

### Open Mirroring with an external publisher

1. Run `.\labs\fci\New-FciMirror.ps1 -Prefix <prefix>` to create an Open Mirroring item in a separate workspace on the capacity. In **Fabric > FCI lab workspace > FciOrders**, copy the landing zone URL and grant the publisher identity write access.
2. Follow the [publisher instructions](publisher/README.md) to publish the initial snapshot and persist its CDC boundary with the synthetic workload paused. Start mirroring once the initial landing files are ready, and verify `dbo.Orders` is queryable through the SQL analytics endpoint. The publisher needs a host with HTTPS egress to OneLake.

The [Rust publisher](publisher-rs/README.md) replaces the prototype for the tests. `.\labs\fci\New-FciPublisher.ps1 -Prefix <prefix>` creates the Open Mirroring item `FciPublisher`, grants the domain controller's managed identity, creates its SQL login and installs the publisher as a scheduled task on the domain controller. The publisher loads both tables while the workload runs. The tests and their results are in [publisher results](publisher-results.md).

![Rust CDC publisher architecture](../../docs/fci-publisher.svg)

## Verify recovery with mirroring enabled

Use a distinct starting order ID for each run. The `Workload` phase commits paced inserts, updates and deletes through the virtual name and logs every operation, with its commit time and physical node, in `dbo.LoadEvents`. Each operation keeps its GUID across retries, so an acknowledgement lost during failover cannot apply the same change twice.

1. **Baseline.** Start `-HostRole DC -Phase Workload -DomainUser -FirstOrderId <id> -WorkloadSeconds 300 -WorkloadRate 10` and, at the same time, `.\labs\fci\Watch-FciNativeMirror.ps1 -Prefix <prefix> -Label baseline -AfterEventId <last event id>`. The watcher records when each event becomes visible at the SQL analytics endpoint, polls the mirroring status, and ends with a parity aggregate.
2. **Planned move.** Repeat with a new order range and `-WorkloadSeconds 420`. At about +150 s, run `-HostRole Node1 -Phase Move -DomainUser`, which moves the role to the other node. Confirm commits on both nodes and that the same mirror stays `Running`.
3. **Node loss.** Restore a healthy two-node cluster and repeat. At about +150 s, stop the owner VM without guest shutdown (`az vm stop --skip-shutdown`). Confirm WSFC moves SQL to the surviving node and the same mirror converges. Start the stopped node afterwards.
4. **Evidence.** Run `.\labs\fci\Measure-FciLanding.ps1 -Prefix <prefix> -Label <label> -BaseRows <processedRows before the run>` to split OneLake landing from endpoint visibility. `-HostRole DC -Phase Status -DomainUser` returns source counts and aggregates; `-Phase Diagnose -DomainUser` returns cluster owners, instance start time, events by node and the recovery lines of the SQL error log.
5. **Publisher restart (Open Mirroring only).** Stop the publisher after landing a batch and before saving its checkpoint. On restart, confirm it resumes the same batch number without a duplicate, and that subsequent updates and deletes reach Fabric.

A brief interruption is expected; success means automatic recovery with the original mirror, no reseed and exact parity.

## Validation status

| Check | Result |
|---|---|
| Azure infrastructure | Domain controller, two SQL nodes with a shared disk, internal load balancer, private NICs only |
| FCI installation | SQL Server 2022 Developer FCI installed on both nodes from Marketplace image media; role moves verified |
| Native mirroring through the VNet data gateway | `Running` with `dbo.Orders` and `dbo.LoadEvents`. Survived a planned move (14.1 s client outage) and an abrupt node loss (24.8 s) without reseed; exact source and Fabric parity. Details in the [results](native-mirror-results.md) |
| Open Mirroring item | Created with the SQL analytics endpoint in `Success`; the prototype publisher passed local tests only |
| Rust CDC publisher | Loaded 21 million rows while writers ran, then kept the same Open Mirroring item through planned moves, node loss, process kills at every publication step, a OneLake outage, a second instance, DDL, a CDC retention gap, a stopped capture job, a revoked workspace role, capacity pauses and a full lab shutdown, with exact parity after each test. Under sustained stress at about 200 transactions per second, `LoadEvents` reached the SQL analytics endpoint in 31 / 117 s (p50 / p95), against 145–160 / 270–297 s with native mirroring; planned moves, owner loss and three moves under the same load kept p95 at 98–190 s against 488–735 s native, once the publisher requested the endpoint metadata refresh. Details in the [publisher results](publisher-results.md) |
| Stress on the smallest sizes | Same mirror through sustained load up to 213 transactions/s, repeated moves, node loss, a saturated shared disk and a 60-million-row CDC cleanup. Details in the [stress results](../stress/stress-results.md) |
| On-premises-like servers | SQL Server 2022 and 2025 FCIs on nested Hyper-V guests, no load balancer, iSCSI SAN, on-premises data gateway cluster: same mirrors through failovers, storage and SAN loss and gateway member loss. Details in the [nested results](../nested/results.md) |

## Shut down

Stop the publisher if it is running. Deallocate the lab VMs with `Set-FciPower.ps1 -Prefix <prefix> -Action Stop` and suspend the capacity with the same command and `-CapacityOnly` if no other lab uses it. Disks and the load balancer remain and can still incur charges. After restarting the lab, check that the native mirror is `Running` and both tables return to `Replicating`.

References: [FCI with Azure shared disks](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-azure-shared-disks-manually-configure) · [FCI load balancer](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-vnn-azure-load-balancer-configure) · [SQL Server mirroring limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations) · [VNet data gateway](https://learn.microsoft.com/en-us/data-integration/vnet/overview) · [Open Mirroring landing zone](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-best-practices).
