# Lab design: an FCI reached through ExpressRoute

This design rebuilds the FCI lab as a customer datacenter connected to Azure through ExpressRoute, with Fabric mirroring through a VNet data gateway in a hub-and-spoke network. It applies the approach in [on-premises validation](on-premises-validation.md) to the ExpressRoute case and runs on ordinary Azure VMs, without nested virtualization. It focuses on the network path; the [nested lab design](nested-lab-design.md) focuses on server configuration and SQL Server 2025.

Status: design only, not built. The nested lab was built instead, because the server configuration mattered more than the network path; its [results](../nested/results.md) include an on-premises data gateway cluster.

![FCI lab behind an ExpressRoute-like link](../../docs/fci-expressroute-lab.svg)

## Simulating ExpressRoute

A real circuit needs a connectivity provider or ExpressRoute Direct ports, and the Azure side needs an ExpressRoute virtual network gateway, which requires a public IP. Creating a Standard public IP fails in the lab subscription (`SubscriptionNotRegisteredForFeature`), which also rules out VPN gateways, Azure Route Server and Azure Firewall. The link is therefore simulated with two Linux routers:

- **Customer edge** in the datacenter VNet: plays the customer's edge router and firewall.
- **ExpressRoute edge** in the hub VNet: plays the ExpressRoute gateway.

The two routers forward plain IP over a VNet peering, without encryption and with an MTU of 1,500 bytes. These properties match ExpressRoute private peering. A site-to-site VPN would add IPsec and reduce the MTU. Azure injects the routes learned over ExpressRoute into the effective routes of every peered subnet; the lab writes the same routes as user-defined routes. Route tables on the gateway's delegated subnet are accepted: a probe route table was associated with the existing lab's delegated subnet and removed.

| Element | Reproduced | Left to the pilot |
|---|---|---|
| Routing | The gateway reaches the FCI only through the two routers, as across a circuit | BGP route propagation and convergence time, circuit maintenance by the provider |
| Link quality | Latency, jitter, loss and a bandwidth cap with `tc netem` and `tc tbf` on the customer edge | Real provider latency and shared bandwidth |
| Link loss | Forwarding stopped on the customer edge | Failover between the two circuit connections; BGP keepalive timers decide how fast the real path fails |
| Gateway throughput | Limited by the router VM size | ExpressRoute gateway SKU limits |

## Topology

All resources are in the region of the Fabric capacity, Sweden Central. The address spaces don't overlap the existing FCI lab (`10.77.0.0/24`).

| VNet | Subnet | Contents |
|---|---|---|
| Datacenter `10.50.0.0/16` | `edge` `10.50.0.0/27` | Customer edge router: Ubuntu, IP forwarding, nftables stateful firewall, `tc` link shaping |
| | `servers-a` `10.50.1.0/24` | FCI node 1, with a secondary IP for the FCI in this subnet |
| | `servers-b` `10.50.2.0/24` | FCI node 2, with a secondary IP for the FCI in this subnet |
| | `storage` `10.50.3.0/24` | iSCSI target VM: Windows Server with iSCSI Target Server and two NICs, one virtual disk for data and log, one for the quorum if a disk witness is used |
| | `infra` `10.50.4.0/24` | Domain controller: AD DS, DNS, AD Certificate Services, file share witness, workload client |
| Hub `10.60.0.0/16` | `er-edge` `10.60.0.0/27` | ExpressRoute edge router: Ubuntu, IP forwarding |
| | `dns-in` `10.60.1.0/28`, `dns-out` `10.60.1.16/28` | Azure DNS Private Resolver; a forwarding ruleset sends the lab domain to the domain controller |
| Fabric spoke `10.61.0.0/24` | `fabric-gateway` `10.61.0.0/27` | VNet data gateway with two members; DNS server set to the resolver's inbound endpoint; service endpoints for Microsoft.Storage and Microsoft.AzureActiveDirectory |

Peerings: datacenter–hub and hub–spoke, both allowing forwarded traffic. The spoke and the datacenter aren't peered, so every packet between them crosses both routers.

Route tables:

| Applied to | Destination | Next hop |
|---|---|---|
| Datacenter `servers-a`, `servers-b`, `storage`, `infra` | `10.60.0.0/15` (hub and spoke) | Customer edge |
| Datacenter `edge` | `10.61.0.0/24` | ExpressRoute edge |
| Hub `er-edge` | `10.50.0.0/16` | Customer edge |
| Hub `dns-out` | `10.50.0.0/16` | ExpressRoute edge |
| Spoke `fabric-gateway` | `10.50.0.0/16` | ExpressRoute edge |
| Spoke `fabric-gateway`, test 6 only | `0.0.0.0/0` | ExpressRoute edge, which has no internet path |

The customer edge firewall allows TCP 1433 from the delegated subnet to the two FCI addresses, DNS from the resolver's outbound subnet to the domain controller, and return traffic; it drops the rest. Storage traffic stays inside the datacenter and doesn't cross the edge.

## FCI and storage

- **Multi-subnet FCI.** Node 1 in `servers-a` and node 2 in `servers-b`, with no load balancer, following Microsoft's [multi-subnet preparation](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-prepare-vm): each node gets a secondary IP for the FCI in its subnet, and the Windows Server 2022 cluster uses a distributed network name. SQL Setup receives both addresses. The Fabric connection uses the FCI's virtual network name.
- **iSCSI instead of the Azure shared disk.** [iSCSI Target Server](https://learn.microsoft.com/en-us/windows-server/storage/iscsi/iscsi-target-server) provides block storage for guest clusters. Each node connects to both target IPs with MPIO, so the storage has two paths like a SAN. The target VM's Premium SSD sets the I/O limits; it should be sized like the current P15 so the results stay comparable.
- **Enterprise certificate.** AD Certificate Services issues a server certificate for the virtual network name, installed on both nodes; the instance forces encryption and the Fabric connection uses `Encrypted`.

## Tests

Each test runs under the workload of the [stress campaign](../stress/README.md) at a rate the source sustains, and ends with the exact parity check on every mirrored table. The numbers match the markers in the diagram.

| # | Scenario | Injection | Measures |
|---|---|---|---|
| 0 | Baseline across the link | No fault; link profiles of 5 ms and 30 ms added delay | Freshness compared with the current lab |
| 1 | Failover across subnets | Planned role move and owner VM stop, with `RegisterAllProvidersIP` 0 and 1 and `HostRecordTTL` 60 and 1,200 s | Client outage, time until the mirror reads from the new owner, reseed or not |
| 2 | Storage path loss | One target NIC disabled; then the target VM restarted | MPIO keeps the instance online on one path; the instance stops and recovers when the whole target is lost |
| 3 | Firewall and link quality | Rule allowing only the current gateway member IPs; 1% packet loss; 50 Mbit/s cap during the initial snapshot of a large table | Errors and recovery, snapshot duration |
| 4 | Link outage | Forwarding stopped on the customer edge for 2, 10 and 30 minutes | Mirror status during the outage, catch-up time, reseed or not |
| 5 | DNS failure | Forwarding rule removed, then the domain controller's DNS service stopped, during a failover | Whether the gateway resolves the name again and how long it keeps a cached address |
| 6 | Gateway changes | Gateway scaled from two to three members; forced default route on the delegated subnet with and without the service endpoints | New member IPs blocked by test 3's rule; whether mirroring needs a path to the internet ([default route note](https://learn.microsoft.com/en-us/data-integration/vnet/create-data-gateways)) |
| 7 | Encrypted connection | Certificate from the lab CA, then the same certificate after expiry | Whether the managed gateway trusts a private CA; the gateway offers no place to install a root certificate, so a failure here decides whether the customer needs a public CA certificate |

Tests 1, 5 and 7 can change the design: the outcome of 1 and 5 shows whether the gateway handles a multi-subnet name, and the outcome of 7 shows which certificate the customer needs.

## Build plan

1. Network: VNets, peerings, route tables, the two routers with cloud-init (forwarding, nftables, `tc`), the DNS Private Resolver.
2. Domain controller with AD Certificate Services, then the iSCSI target VM.
3. Two nodes, MPIO and iSCSI sessions, cluster validation, multi-subnet SQL Server 2022 FCI with the certificate.
4. Spoke delegated subnet, VNet data gateway with two members, connection by name, mirror. The existing lab scripts (`New-FciInfrastructure.ps1`, `Invoke-FciGuest.ps1`, `New-FciNativeMirror.ps1`) provide the guest phases and the mirror creation; the network, storage and multi-subnet setup are new.
5. Tests 0 to 7, results in a new results page.

VM sizes follow the stress campaign: `Standard_D2s_v5` for the nodes, the routers and the target, `Standard_B2ms` for the domain controller, F2 for the capacity. The tenant's nightly deallocation also stops the routers and the target, so the routers' configuration must persist across restarts.

## What remains for the pilot

The lab doesn't reproduce BGP behavior on a real circuit, a SAN controller's failover, an FCI address that moves by ARP in a single subnet, or the customer's own firewall and DNS servers. The [pilot on the customer's pre-production FCI](on-premises-validation.md#pilot-on-the-customers-pre-production-fci) covers them.
