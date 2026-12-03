# Carrying the FCI result to an on-premises installation

The FCI lab ran on Azure VMs, reached SQL Server through a Fabric VNet data gateway and connected to the instance through an Azure load balancer IP. An on-premises FCI reaches Fabric either through an on-premises data gateway or through a VNet data gateway in an Azure VNet connected to the datacenter (see [Reaching the datacenter with the VNet data gateway](#reaching-the-datacenter-with-the-vnet-data-gateway)), behind the customer's firewall and proxy, on SAN storage and with the customer's security and operations stack. This page lists what the lab did not reproduce, the lab upgrades that close the largest gaps, and the acceptance criteria for a pilot.

## What the Azure lab did not reproduce

| Area | In the lab | Typical on-premises | What can go wrong |
|---|---|---|---|
| Gateway | VNet data gateway, one member, managed by Microsoft in a delegated subnet, in the same VNet as SQL Server | Either the VNet data gateway across ExpressRoute or site-to-site VPN, or an [on-premises data gateway](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-onprem) on customer Windows servers, often as a cluster | With the VNet data gateway: the hybrid link, its routing, DNS and firewall rules sit on the data path (see the section below). With the on-premises data gateway: different software on the data path. The gateway [needs outbound TCP 443, 5671–5672 and 9350–9354](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-communication) to Azure Relay; a firewall, a proxy or TLS inspection can block it. Gateway host sizing and monthly updates were not tested; the [nested lab](../nested/results.md#test-7-gateway-members) tested the loss of one and of both members of an on-premises data gateway cluster. |
| Address of the instance | Single subnet; the virtual network name answers on an Azure load balancer IP, and the Fabric connection uses that IP | Fabric connects to the virtual network name through DNS. In a single subnet the IP moves between nodes. In a multi-subnet cluster each subnet has its own IP and DNS changes at failover | After a multi-subnet failover the gateway can keep trying the old IP. Without `MultiSubnetFailover` support, reconnection waits for connection timeouts or for the DNS record TTL (20 minutes by default when `RegisterAllProvidersIP` is 0). The gateway host can also cache the old DNS answer. |
| Encryption and authentication | `NotEncrypted`, SQL authentication, self-signed certificate | Forced encryption with a certificate from the enterprise CA; some instances allow Windows authentication only | The encrypted path failed in the Azure VM labs with the self-signed certificate. The [nested lab](../nested/results.md#setup) ran `Encrypted` with a certificate from the domain CA, validated by the gateway, without forcing encryption on the server. Its [test 8](../nested/results.md#test-8-connection-creation-through-the-on-premises-gateway) maps the gateway errors at connection creation to their causes. With the on-premises data gateway it showed that an untrusted certificate doesn't stop the creation of an `Encrypted` connection but stops replication later, and that Windows authentication works for both. |
| Storage | Azure shared disk P15, no host caching or bursting | SAN with controller cache and multipath I/O | Better read performance is likely. Failover timing depends on disk arbitration and multipath settings. The [nested lab](../nested/results.md#test-2-storage) used an iSCSI SAN with MPIO; both mirrors held through the loss of one path and a 90 s SAN outage. |
| SQL Server version | SQL Server 2022 Developer, Windows Server 2022 | 2016–2022 at various CUs, Standard or Enterprise; possibly 2025 | Mirroring from SQL Server 2025 uses the change feed and Azure Arc instead of CDC ([supported environments](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server)); the Azure VM labs don't cover it, because neither Fabric nor Arc supports it on an Azure VM. The [nested lab](../nested/results.md) tested a SQL Server 2025 FCI in Hyper-V guests; Arc doesn't configure the managed identity on an FCI, so the lab [set it on each node](../nested/results.md#sql-server-2025-identity-on-an-fci). Older versions and CUs have different CDC fixes. |
| Schema | Two tables with integer primary keys | Hundreds of tables and varied types | [Table limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations): tables without a primary key are skipped on 2016–2022, some types aren't replicated, character keys with case-insensitive collations can duplicate rows, and at most 1,000 tables per mirror. |
| Schema changes | None | Releases with DDL and `.dacpac` deployments | On 2016–2022 a DDL change on a mirrored table stops mirroring for that table until CDC is re-enabled, and the table is then reseeded. |
| Existing CDC and replication | None before the lab | CDC already in use by other tools, transactional replication | Existing capture instances without net changes stop incremental replication (seen in the [standalone lab](../../RESULTS.md)). A table can have at most two capture instances, and transactional replication shares the log reader with CDC. |
| Workload shape | Steady synthetic inserts, updates and deletes | Nightly batches, index maintenance, long transactions | Log bursts raise CDC capture lag, and long transactions hold log truncation ([CDC administration and monitoring](https://learn.microsoft.com/en-us/sql/relational-databases/track-changes/administer-and-monitor-change-data-capture-sql-server)). |
| Operations | Manual failovers only | Cluster-Aware Updating, CU installs, backup software, antivirus, account policies | Rolling patching causes repeated failovers and runs upgrade scripts at instance start. CDC jobs fail if their owner account is disabled. Backup tools can conflict with log management. |
| Network to Fabric | Azure backbone, same region as the capacity | Shared internet or ExpressRoute uplink, higher round-trip time | The initial snapshot and the catch-up after an outage are limited by uplink bandwidth. |
| Tenant controls | Defaults | Conditional Access, Fabric private links, outbound access protection | Gateway registration, the connection or the mirror can be blocked by tenant policies. |

## Reaching the datacenter with the VNet data gateway

The SQL Server mirroring [tutorial](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-tutorial) accepts either gateway type, provided the gateway's network can connect to the instance. A VNet data gateway therefore reaches an on-premises FCI when its VNet has private connectivity to the datacenter, through ExpressRoute private peering or a site-to-site VPN, usually via a hub VNet. The gateway sends TDS to the instance's private address, as it did in the lab; only the route between the delegated subnet and the cluster changes.

Compared with the on-premises data gateway, this option needs no gateway servers in the datacenter and no outbound openings toward Azure Relay. Microsoft operates and updates the gateway, and the capacity pays for it in CU. The lab already validated the gateway and the FCI behavior; the new elements are:

| Element | Requirement | What can go wrong |
|---|---|---|
| Routing | The delegated subnet's prefix is advertised to the datacenter, and the datacenter's prefix reaches the gateway VNet (peering with gateway transit when a hub is used) | Return traffic follows another path or is dropped; an asymmetric route through a stateful firewall resets the sessions |
| Datacenter firewall | TCP 1433 (or the instance port) allowed from the whole delegated subnet range, because gateway members take any address in it | A rule written for a single IP breaks when the gateway scales or is recreated |
| DNS | The gateway VNet uses DNS servers that resolve the customer's domain, such as domain controllers or a Private DNS Resolver with a forwarding rule | The virtual network name doesn't resolve; using the IP instead fails as soon as the IP changes in a multi-subnet cluster. Hypothesis to verify: the gateway uses the VNet's DNS servers |
| Link | ExpressRoute or VPN bandwidth, latency and redundancy | A tunnel drop is a mirroring outage of the same kind as a gateway outage; the initial snapshot shares the link with other traffic. VPN tunnels also reduce MTU |
| Region | The gateway lives in the VNet's region, which should be close to the datacenter link and the capacity | Cross-region traffic adds latency and cost |

## Lab upgrades, ranked by the confidence they add

When the servers matter more than the network path, the [nested lab](../nested/README.md) combines a single-subnet cluster without a load balancer, an iSCSI SAN, an on-premises data gateway cluster and a SQL Server 2025 FCI. Its [results](../nested/results.md) cover upgrade 3 for the certificate chain, a self-signed certificate and Windows authentication (no hardened baseline); upgrades 4 and 5 were [not run](../nested/results.md#not-run) and remain for the pilot.

1. **Simulated datacenter with the customer's gateway choice.** Add a separate VNet that plays the customer site and move the FCI into it.
   - *VNet data gateway:* connect the site VNet to a hub and a gateway spoke through routers that stand in for ExpressRoute or a VPN, with DNS served by the lab domain controller and a firewall rule for the delegated subnet range. Add tests for a link outage during load and a scaled gateway taking new addresses. The [ExpressRoute lab design](expressroute-lab-design.md) details this variant.
   - *On-premises data gateway:* install two on-premises data gateway members in a cluster in the site VNet and route all egress through Azure Firewall with only the documented gateway FQDNs and ports, optionally through an explicit proxy. Add tests for the loss of one gateway member, both members down for 10 minutes, a gateway update, and a firewall rule removed during load.

   In both cases repeat the baseline, planned move and node-loss tests. This tests the network path that carries every on-premises mirror.
2. **Multi-subnet FCI connected by name.** Rebuild the FCI with one node per subnet and no load balancer, which Microsoft recommends [to match the on-premises experience](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-overview). Point the Fabric connection at the virtual network name. Run failovers across subnets with `RegisterAllProvidersIP` set to 1 and to 0, and with a short `HostRecordTTL`, and measure how long the gateway takes to reconnect. A single-subnet on-premises cluster keeps the same IP across failovers, as the load balancer did in the current lab, so the current results already cover that case from the gateway's side; the next section covers how network devices handle the moved IP.
3. **Enterprise PKI and a hardened instance.** Add Active Directory Certificate Services to the lab domain, issue a certificate for the virtual network name on both nodes, force encryption, and switch the Fabric connection to `Encrypted`. After CDC is enabled, reduce the mirroring login to the documented minimum. If the customer's instances use Windows authentication only, test that mode through the on-premises gateway.
4. **A database shaped like the customer's.** Load the customer's schema with anonymized or generated data. Add scripted events: a DDL release, an index rebuild of the largest table, a two-hour batch and a long open transaction. Measure capture lag, log use and Fabric freshness.
5. **Customer versions and operations.** Use the customer's SQL Server version, CU, edition and Windows Server version. During load, run Cluster-Aware Updating and a CU install on the FCI, and the customer's backup software.
6. **Uplink limits.** Throttle the gateway hosts' outbound bandwidth to the customer's uplink with a Windows QoS policy. Time an initial snapshot of the largest table and the catch-up after a 30-minute gateway outage.

## A datacenter-like environment, with or without nested virtualization

Most of what makes a datacenter different sits above layer 2 and can run on ordinary Azure VMs in the site VNet:

| Datacenter element | Azure VM equivalent without nesting |
|---|---|
| Perimeter firewall and router | A network virtual appliance (OPNsense, pfSense or a Linux router) with user-defined routes forcing all site traffic through it; it terminates the IPsec tunnel to the gateway VNet like a customer edge device |
| SAN with multipath | A storage VM running Windows Server iSCSI Target Server, which supports the SCSI-3 persistent reservations that failover clustering needs, reached by both nodes over two subnets with MPIO; it replaces the Azure shared disk |
| WAN or internet uplink | `tc netem` and `tc tbf` on the Linux router to add latency, jitter, loss and a bandwidth cap |
| Corporate proxy with TLS inspection | Squid with SSL bump and a CA trusted by the gateway hosts |
| Domain services | The lab domain controller with integrated DNS, AD Certificate Services and Group Policy hardening |

What Azure VMs can't reproduce is layer 2. The Azure network ignores gratuitous ARP and floating IPs, so a single-subnet virtual network name whose IP moves between nodes, the most common on-premises FCI, needs a load balancer or a DNN in Azure. Nested Hyper-V restores that behavior: one large VM with nested virtualization support (for example the Dsv5 or Esv5 series) runs an internal virtual switch, the two cluster nodes, the iSCSI target and a router VM that connects the nested network to the Azure VNet. It also brings hypervisor events such as live migration of a cluster node.

Nesting also makes SQL Server 2025 testable. Its mirroring needs Azure Arc, and Arc refuses SQL Server on Azure VMs; nested guests have no Azure guest agent and, with the metadata endpoints blocked, look like on-premises machines to Arc.

Nesting costs fidelity elsewhere. Disk and network latency are those of two virtualization layers, so failover and freshness timings stop being representative, and a single host is a shared point of failure. For the moved IP, the remaining risk lies in the customer's network devices: a router or firewall that ignores gratuitous ARP keeps sending traffic to the old node until its ARP entry expires. Testing that needs the customer's devices, so the pilot covers it better.

Recommended order:

- **Servers first** (the customer's network is out of scope or already proven): the [nested lab](../nested/README.md), built and tested, then the pilot. This is the only lab path for SQL Server 2025.
- **Network path first** (ExpressRoute, VPN, firewall and proxy): the datacenter VNet without nesting (upgrades 1, 2, 3 and 6 on the components above, detailed in the [ExpressRoute lab design](expressroute-lab-design.md)), then the pilot.

## Pilot on the customer's pre-production FCI

Only the customer's environment shows the real SAN behavior, the network and security stack, and the operational tooling together. Run the lab scenarios there, on a pre-production FCI with production-like data, before any production decision. The pilot passes when:

- the mirror stays `Running` without reseed through a planned move, a node loss, a gateway member loss and a patching cycle;
- source and Fabric match exactly after each test (row counts and checksums on every mirrored table);
- the gateway reconnects within an agreed time after each failover;
- freshness at peak load meets the analytical requirement;
- CDC retention, the cleanup schedule and log monitoring are configured and alerting.

The FCI remains outside Microsoft's support statement for Fabric mirroring, so a passed pilot also needs a written position from Microsoft before production use.
