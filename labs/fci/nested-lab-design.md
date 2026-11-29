# Lab design: on-premises-like FCI servers on a nested Hyper-V host

This design rebuilds the FCI lab so that the servers resemble a customer's on-premises installation as closely as a lab allows. The network stays simple; the effort goes into the cluster, the SQL Server instances and their operations. It complements [on-premises validation](on-premises-validation.md), and the [ExpressRoute lab design](expressroute-lab-design.md) remains the variant for the network path.

Status: built and tested. The build is in [labs/nested](../nested/README.md) and the outcome of each test in the [nested lab results](../nested/results.md); both FCIs stayed mirrored through every test that ran.

![Nested Hyper-V lab with two FCIs](../../docs/fci-nested-lab.svg)

## The address of the instance

A single-subnet on-premises FCI keeps one IP address for its whole life. The IP address resource belongs to the SQL Server role; at failover the new owner brings it online and announces it with gratuitous ARP. Clients and the data gateway keep connecting to the same name and the same address, and no load balancer is involved. In Azure the network ignores ARP, so the current lab put an internal load balancer in front of the nodes to keep the address stable. Fabric connected to that load balancer IP, and the mirror reconnected by itself after every planned and unplanned failover ([results](native-mirror-results.md)). The case of a stable address is therefore already covered for SQL Server 2016–2022 through a VNet data gateway.

Microsoft doesn't publish why it lists the FCI as [unsupported](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations). Two situations add risks that a stable address doesn't remove:

- **Multi-subnet FCI.** Each subnet has its own IP, and DNS points to the new one after failover. The [ExpressRoute design](expressroute-lab-design.md) tests this case.
- **SQL Server 2025.** Mirroring needs Azure Arc and the managed identity of SQL Server ([tutorial](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-tutorial)). Arc creates one system-assigned identity per machine, and for availability groups Microsoft asks to grant every secondary node's identity Contributor on the workspace. In an FCI the owner node changes at failover, and with it the identity that authenticates to Fabric. Microsoft Entra authentication [isn't supported](https://learn.microsoft.com/en-us/sql/sql-server/azure-arc/managed-identity) with FCIs, and Arc [doesn't support](https://learn.microsoft.com/en-us/sql/sql-server/azure-arc/support-for-fci) FCIs with multiple network names. According to the [Mirroring Book](https://github.com/MarkPryceMaherMSFT/Mirroring-Book/blob/main/docs/Part%202-%20Source-Specific%20Mirroring%20Guides/24%20-%20SQL%20Server%202025.md) by a Microsoft author, SQL Server 2025 publishes the snapshot and the changes to OneLake itself, with that identity, while the gateway carries only the control connection.

## Why a nested host

| Need | Azure VMs | Nested Hyper-V guests |
|---|---|---|
| Single-subnet FCI without a load balancer | Not possible: Azure needs a load balancer or a distributed network name | The IP moves by ARP on the Hyper-V switch, as on-premises |
| SQL Server 2025 mirroring | Fabric doesn't support it on Azure VMs, and Arc lists [SQL Server in Azure VMs](https://learn.microsoft.com/en-us/sql/sql-server/azure-arc/prerequisites) as unsupported. Arc's [evaluation procedure](https://learn.microsoft.com/en-us/azure/azure-arc/servers/plan-evaluate-on-azure-virtual-machine) disables the Azure guest agent, which removes Run Command | Guests have no Azure guest agent. A firewall rule blocks the Azure metadata endpoints 169.254.169.254 and 169.254.169.253, as the evaluation procedure prescribes, so Arc sees ordinary on-premises machines |
| Shared storage like a SAN | Azure shared disk, or an iSCSI target VM | iSCSI target guest over two storage switches with MPIO |
| Hypervisor events | Not available | Guest power-off, network disconnect, live migration |
| Automation | Run Command per VM | Run Command on the host, PowerShell Direct into the guests |

What nesting changes: disk and network latency come from two virtualization layers, so failover and freshness timings are indicative only, and the host is a single point of failure. Configuration and behavior, which are the goal here, are unaffected.

Hypothesis to verify first: Arc accepts the guests and Fabric accepts mirroring from SQL Server 2025 on them. If Arc refuses, the SQL Server 2025 track moves to a non-Azure host and the SQL Server 2022 track continues unchanged. Verified in the build: Arc onboarded both nodes and the SQL Server 2025 mirror replicated.

## Topology

The host is one `Standard_E16s_v5` (16 vCPUs, 128 GiB, nested virtualization supported) with Windows Server 2022 Datacenter, Hyper-V and a Premium SSD data disk for the VHDX files. It has a private NIC only; guests reach the internet through NAT on the host. If the subscription allows a public IP, a NAT gateway on the host subnet gives the lab a fixed egress address for allow-list tests.

| Guest | vCPU / RAM | Role |
|---|---|---|
| DC01 | 2 / 4 GiB | AD DS, DNS, AD Certificate Services, Group Policy, file share witness, workload client |
| SAN01 | 2 / 4 GiB | Windows Server iSCSI Target Server with one portal on each storage switch; LUNs for each FCI's data and log |
| SQLN1, SQLN2 | 4 / 16 GiB each | Cluster nodes with one NIC on the datacenter switch and one on each storage switch, MPIO, Arc Connected Machine agent |
| GW01, GW02 | 2 / 8 GiB each | On-premises data gateway in standard mode, two members in one cluster |

Switches: `datacenter` (internal, 192.168.50.0/24, NAT on the host), `storage-a` and `storage-b` (private). The cluster has one subnet and a file share witness on DC01. It hosts two FCIs, a common on-premises layout:

- **FCI 2022:** SQL Server 2022 Developer, the CDC path used by every lab so far.
- **FCI 2025:** SQL Server 2025 Developer, the change feed path with Arc.

Each FCI has its own network name, IP, LUNs and SQL Server Agent. The on-premises data gateway fits a datacenter without an Azure VNet. A VNet data gateway is also possible if the host routes the internal switch to the Azure VNet; the ExpressRoute design covers that path.

## Server configuration to copy from the customer

Each row is a question for the customer's DBA and server teams. The lab default applies when the answer is unknown.

| Area | Ask the customer | Lab default |
|---|---|---|
| Platform | Hypervisor or physical servers, Windows Server version and patch level | Hyper-V, Windows Server 2022, current updates |
| Cluster | Single or multi-subnet, witness type, number of nodes and instances per cluster | Single subnet, file share witness, two nodes, two instances |
| Storage | SAN type, multipath policy, LUN layout, TempDB placement | iSCSI with MPIO round robin, separate data and log LUNs, TempDB on local disks |
| SQL Server | Version, CU, edition, collation, named or default instance, port | 2022 and 2025 at the latest CU, named instances, fixed port, SQL Server Browser on (the cluster resource of a named FCI needs it) |
| Accounts | Service accounts or gMSAs, SQL Server Agent job owners | gMSAs; CDC jobs owned by `sa` |
| Authentication | Windows-only or mixed mode, password policy for SQL logins | Mixed mode, SQL login for Fabric with the domain password policy |
| Encryption | Forced encryption, certificate issuer, TLS versions allowed | Forced encryption with an AD CS certificate for each network name, TLS 1.2 only |
| Hardening | Security baseline, antivirus or EDR and its exclusions | Microsoft security baseline GPO, Defender with SQL Server exclusions |
| Backup | Tool, log backup frequency, VSS snapshots | Native backups with a log backup every 15 minutes |
| Patching | Cluster-Aware Updating, CU process, maintenance windows | Cluster-Aware Updating for Windows, rolling CU installs |
| Egress | Proxy, TLS inspection, allowed Azure endpoints | NAT through the host, then a proxy-only variant |

Authentication needs an early answer. The mirroring tutorial documents SQL logins and Microsoft Entra logins, and Entra authentication isn't supported on FCIs. An instance that allows Windows authentication only would need mixed mode for the Fabric login; whether the on-premises gateway accepts a Windows account for mirroring is undocumented and becomes a test.

## Tests

Every test runs under the [stress](../stress/README.md) workload at a rate the nested source sustains, on both FCIs unless stated, and ends with the exact parity check on every mirrored table. The numbers match the diagram.

| # | Scenario | Measures |
|---|---|---|
| 0 | Baseline: mirror both FCIs through the gateway cluster | Freshness; SQL Server 2025 initial snapshot path |
| 1 | Planned role move; owner guest powered off; owner's datacenter NIC disconnected | The same IP comes online on the other node; outage seen by the gateway; reseed or not |
| 2 | One storage switch disconnected; then SAN01 restarted | MPIO keeps the instance online; the instance stops and recovers with the target |
| 3 | FCI 2025 fails over to a node whose Arc identity has no Fabric permission; then permission granted to both nodes | Whether publishing stops and with which error; recovery after the grant; data loss or reseed |
| 4 | Rolling CU upgrade of each FCI; Cluster-Aware Updating run for Windows | Mirroring across mixed-version nodes and the upgrade scripts at instance start |
| 5 | Forced encryption with the AD CS certificate, connection set to `Encrypted`; security baseline GPO applied with mirroring running | The gateway trusts the domain root through GPO; nothing in the baseline breaks the mirror |
| 6 | DDL release on a mirrored table; two-hour open transaction; log backups; CDC job owner disabled on FCI 2022 | 2022 stops the table until CDC is re-enabled; 2025 reseeds the table; log growth and recovery |
| 7 | One gateway member stopped; both members stopped for 10 minutes; egress to OneLake blocked for the SQL Server 2025 nodes | Failover between members; catch-up time; behavior of the change feed while it can't publish |

Tests 3 and 5 decide what to ask of the customer: test 3 shows whether both nodes' identities need Fabric permissions before a SQL Server 2025 FCI goes live, and test 5 shows whether the enterprise certificate works end to end. The [results](../nested/results.md) report what each test found, including how the SQL Server 2025 identity behaves at failover.

## Build plan

1. Host VM, data disk, Hyper-V role, switches and NAT. Guests from a Windows Server 2022 image, configured through PowerShell Direct.
2. DC01 with AD CS and the baseline GPO; SAN01 with the LUNs; the IMDS block in a GPO for all guests.
3. Nodes, MPIO, cluster validation, the two FCIs with gMSAs and certificates; Arc on both nodes for FCI 2025.
4. Gateway cluster on GW01 and GW02, connections by network name, two mirrored databases. [source.sql](source.sql) and the stress procedures provide the schema and the workload; the scripts for the host, the guests and the gateway registration are new.
5. Tests 0 to 7, results in a new results page.

## What remains for the pilot

The lab can't reproduce the customer's hypervisor (for example VMware shared disks and vMotion), SAN controller failover, network devices that must accept the moved IP, the customer's security agents, or production timings. The [pilot](on-premises-validation.md#pilot-on-the-customers-pre-production-fci) covers them.
