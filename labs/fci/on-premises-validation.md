# Carrying the FCI result to an on-premises installation

The FCI lab ran on Azure VMs, reached SQL Server through a Fabric VNet data gateway and connected to the instance through an Azure load balancer IP. An on-premises FCI usually reaches Fabric through an on-premises data gateway, behind the customer's firewall and proxy, on SAN storage and with the customer's security and operations stack. This page lists what the lab did not reproduce, the lab upgrades that close the largest gaps, and the acceptance criteria for a pilot.

## What the Azure lab did not reproduce

| Area | In the lab | Typical on-premises | What can go wrong |
|---|---|---|---|
| Gateway | VNet data gateway, one member, managed by Microsoft in a delegated subnet | [On-premises data gateway](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-onprem) on customer Windows servers, often as a cluster | Different software on the data path. The gateway [needs outbound TCP 443, 5671–5672 and 9350–9354](https://learn.microsoft.com/en-us/data-integration/gateway/service-gateway-communication) to Azure Relay; a firewall, a proxy or TLS inspection can block it. Gateway host sizing, monthly updates and the loss of a gateway member were not tested. |
| Address of the instance | Single subnet; the virtual network name answers on an Azure load balancer IP, and the Fabric connection uses that IP | Fabric connects to the virtual network name through DNS. In a single subnet the IP moves between nodes. In a multi-subnet cluster each subnet has its own IP and DNS changes at failover | After a multi-subnet failover the gateway can keep trying the old IP. Without `MultiSubnetFailover` support, reconnection waits for connection timeouts or for the DNS record TTL (20 minutes by default when `RegisterAllProvidersIP` is 0). The gateway host can also cache the old DNS answer. |
| Encryption and authentication | `NotEncrypted`, SQL authentication, self-signed certificate | Forced encryption with a certificate from the enterprise CA; some instances allow Windows authentication only | The encrypted path failed in the lab with the self-signed certificate and was never tested with a trusted certificate. Instances without SQL authentication need an authentication method that both the gateway and mirroring accept. |
| Storage | Azure shared disk P15, no host caching or bursting | SAN with controller cache and multipath I/O | Better read performance is likely. Failover timing depends on disk arbitration and multipath settings that the lab could not reproduce. |
| SQL Server version | SQL Server 2022 Developer, Windows Server 2022 | 2016–2022 at various CUs, Standard or Enterprise; possibly 2025 | Mirroring from SQL Server 2025 uses the change feed and Azure Arc instead of CDC ([supported environments](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server)); none of the lab results apply to it, and it can't be tested on an Azure VM. Older versions and CUs have different CDC fixes. |
| Schema | Two tables with integer primary keys | Hundreds of tables and varied types | [Table limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations): tables without a primary key are skipped on 2016–2022, some types aren't replicated, character keys with case-insensitive collations can duplicate rows, and at most 1,000 tables per mirror. |
| Schema changes | None | Releases with DDL and `.dacpac` deployments | On 2016–2022 a DDL change on a mirrored table stops mirroring for that table until CDC is re-enabled, and the table is then reseeded. |
| Existing CDC and replication | None before the lab | CDC already in use by other tools, transactional replication | Existing capture instances without net changes stop incremental replication (seen in the [standalone lab](../../RESULTS.md)). A table can have at most two capture instances, and transactional replication shares the log reader with CDC. |
| Workload shape | Steady synthetic inserts, updates and deletes | Nightly batches, index maintenance, long transactions | Log bursts raise CDC capture lag, and long transactions hold log truncation ([CDC administration and monitoring](https://learn.microsoft.com/en-us/sql/relational-databases/track-changes/administer-and-monitor-change-data-capture-sql-server)). |
| Operations | Manual failovers only | Cluster-Aware Updating, CU installs, backup software, antivirus, account policies | Rolling patching causes repeated failovers and runs upgrade scripts at instance start. CDC jobs fail if their owner account is disabled. Backup tools can conflict with log management. |
| Network to Fabric | Azure backbone, same region as the capacity | Shared internet or ExpressRoute uplink, higher round-trip time | The initial snapshot and the catch-up after an outage are limited by uplink bandwidth. |
| Tenant controls | Defaults | Conditional Access, Fabric private links, outbound access protection | Gateway registration, the connection or the mirror can be blocked by tenant policies. |

## Lab upgrades, ranked by the confidence they add

1. **On-premises data gateway in a simulated datacenter.** Add a separate VNet that plays the customer site, with two on-premises data gateway members in a cluster and no VNet data gateway. Route all egress through Azure Firewall with only the documented gateway FQDNs and ports, optionally through an explicit proxy. Repeat the baseline, planned move and node-loss tests, then add: loss of one gateway member, both members down for 10 minutes, a gateway update, and a firewall rule removed during load. This tests the component that carries every on-premises mirror.
2. **Multi-subnet FCI connected by name.** Rebuild the FCI with one node per subnet and no load balancer, which Microsoft recommends [to match the on-premises experience](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-overview). Point the Fabric connection at the virtual network name. Run failovers across subnets with `RegisterAllProvidersIP` set to 1 and to 0, and with a short `HostRecordTTL`, and measure how long the gateway takes to reconnect. A single-subnet on-premises cluster keeps the same IP across failovers, as the load balancer did in the current lab, so the current results already cover that case.
3. **Enterprise PKI and a hardened instance.** Add Active Directory Certificate Services to the lab domain, issue a certificate for the virtual network name on both nodes, force encryption, and switch the Fabric connection to `Encrypted`. After CDC is enabled, reduce the mirroring login to the documented minimum. If the customer's instances use Windows authentication only, test that mode through the on-premises gateway.
4. **A database shaped like the customer's.** Load the customer's schema with anonymized or generated data. Add scripted events: a DDL release, an index rebuild of the largest table, a two-hour batch and a long open transaction. Measure capture lag, log use and Fabric freshness.
5. **Customer versions and operations.** Use the customer's SQL Server version, CU, edition and Windows Server version. During load, run Cluster-Aware Updating and a CU install on the FCI, and the customer's backup software.
6. **Uplink limits.** Throttle the gateway hosts' outbound bandwidth to the customer's uplink with a Windows QoS policy. Time an initial snapshot of the largest table and the catch-up after a 30-minute gateway outage.

Reproducing a single-subnet cluster IP that moves by ARP, or an iSCSI SAN, needs nested Hyper-V or physical hardware. Upgrade 2 and the pilot below cover the same risks at lower cost.

## Pilot on the customer's pre-production FCI

Only the customer's environment shows the real SAN behavior, the network and security stack, and the operational tooling together. Run the lab scenarios there, on a pre-production FCI with production-like data, before any production decision. The pilot passes when:

- the mirror stays `Running` without reseed through a planned move, a node loss, a gateway member loss and a patching cycle;
- source and Fabric match exactly after each test (row counts and checksums on every mirrored table);
- the gateway reconnects within an agreed time after each failover;
- freshness at peak load meets the analytical requirement;
- CDC retention, the cleanup schedule and log monitoring are configured and alerting.

The FCI remains outside Microsoft's support statement for Fabric mirroring, so a passed pilot also needs a written position from Microsoft before production use.
