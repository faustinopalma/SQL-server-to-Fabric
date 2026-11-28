# Native Fabric mirroring from a SQL Server 2022 FCI

This test connects the native Fabric SQL Server mirroring connector to a two-node SQL Server 2022 failover cluster instance (FCI) through a Fabric VNet data gateway. Microsoft lists FCIs under [database-level limitations](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations): "Fabric Mirroring doesn't currently support a failover cluster instance." The lab measures how the configuration behaves anyway, so that the gap between the documented position and observed behavior is explicit before any design decision.

![Native Fabric mirroring from a SQL Server 2022 FCI through a VNet data gateway](../../docs/fci-native-mirror.svg)

## Result

One mirrored database stayed in `Running` state through a planned role move and an abrupt loss of the owner node. Both tables stayed `Replicating`, the mirror was never restarted or reseeded, and the final source and Fabric aggregates matched exactly. Failovers delayed delivery by about one extra batch cycle.

The result describes this lab only. Since the configuration is unsupported, a production design based on it needs a written position from Microsoft, for example through a support case or the account team.

## Setup

| Component | Configuration |
|---|---|
| Source | SQL Server 2022 Developer FCI on two Windows Server 2022 VMs, Azure shared disk, file share witness on the lab domain controller, single subnet |
| Client access point | Virtual network name with a Standard internal load balancer IP; the probe answers on the owner node |
| Gateway | Fabric VNet data gateway in a delegated `/28` subnet of the same VNet; Windows Firewall on both nodes allows TCP 1433 from the gateway subnet |
| Fabric connection | SQL Server connection to the load balancer IP on port 1433, SQL authentication with a dedicated login, encryption `NotEncrypted` |
| Mirrored tables | `dbo.Orders` (insert, update, delete) and `dbo.LoadEvents` (append-only log with the commit time and physical node of every operation); CDC enabled, capture polling interval 1 s |
| Capacity | Fabric F2 |
| Workload | 10 operations per second through the virtual name, mixing inserts, updates and deletes; every operation keeps its GUID across retries, so a commit acknowledged during a failover is applied once |

The SQL login exists once in the FCI instance, so it moves with the role and needs no synchronization between nodes. SQL Server Agent and the CDC capture and cleanup jobs also move with the instance.

### Connection encryption

With encryption `Encrypted`, mirroring failed with `AuthenticationError Invalid Credentials`, and the SQL error log recorded no failed login (no error 18456). The FCI used its self-signed certificate. The same login worked with `NotEncrypted`. The [standalone lab](../../RESULTS.md) showed the same behavior against a single VM, so the failure is not specific to the FCI. Hypothesis: the gateway rejects the untrusted certificate during the TLS handshake and reports it as an authentication error. A production deployment should install a certificate issued by a trusted CA, with the virtual network name in its subject, on both nodes and repeat the test with `Encrypted`.

## Measurements

Each run used its own order ID range. The watcher polled the Fabric SQL analytics endpoint every 2 s for new `LoadEvents` rows and the mirroring status API every 10 s.

- **End-to-end latency:** time from the source commit to the row's first appearance at the SQL analytics endpoint.
- **OneLake landing:** time from the source commit to the status API reporting a batch that includes it (`processedRows`, `lastSyncDateTime`). Accuracy is about ±10 s because of status polling.
- **Endpoint lag:** extra delay between OneLake landing and endpoint visibility.

| Run | Operations | Client retries | Longest client write outage | Commits per node | End-to-end p50 / p95 / max | OneLake landing p50 / p95 / max | Endpoint lag p50 / max | Longest gap between batches |
|---|---|---|---|---|---|---|---|---|
| Baseline, no failover, 300 s | 3,000 | 0 | none | Node 1: 3,000 | 68 / 101 / 116 s | 50 / 78 / 87 s | −1.5 / 65 s | 69 s |
| Planned role move at +150 s, 420 s | 4,200 | 4 | 14.1 s | Node 1: 1,716; Node 2: 2,484 | 122 / 286 / 307 s | 58 / 110 / 131 s | 31 / 198 s | 119 s |
| Owner VM stopped without guest shutdown at +150 s, 420 s | 4,200 | 5 | 24.8 s | Node 2: 1,372; Node 1: 2,828 | 88 / 233 / 254 s | 46 / 100 / 117 s | 32 / 137 s | 105 s |

Notes:

- In steady state, F2 landed a batch every 60–70 s. Each failover stretched one interval to about 105–120 s, so the cost was roughly one extra cycle.
- Endpoint visibility added between 0 and 200 s on top of landing, which explains most of the end-to-end tail. The standalone lab, also on F2, measured an end-to-end median of about 30 s (see [RESULTS.md](../../RESULTS.md)) with 12 sequential changes at low rate. The higher values here are attributed to batch timing and endpoint refresh under a sustained 10 operations per second, which the FCI does not influence. This is an inference from two different workloads.
- In the node loss run, SQL Server recovery on the surviving node rolled forward 5,157 transactions in 2 s. The workload saw a longest gap of 40 s between consecutive commits, including client retry back-off.
- The baseline watcher window ended while the last 53 events were still in flight; the final parity query confirmed all 3,000.
- In the node loss run, the status API returned 401 after the cached token expired, so landing statistics cover 3,321 of 4,200 events. The watcher now refreshes its tokens every 5 minutes.
- `processedRows` grew monotonically from 3,000 to 7,200 during the planned move and continued from there in the node loss run. A reseed would have restarted the counter with a full snapshot.

### Parity after all runs

Aggregates over the three runs, read from the source through the virtual name and from the Fabric SQL analytics endpoint:

| Measure | Source | Fabric |
|---|---|---|
| `Orders` rows | 2,851 | 2,851 |
| Sum of `OrderId` | 318,517,501 | 318,517,501 |
| Sum of `Amount` | 34,210.00 | 34,210.00 |
| `LoadEvents` rows | 11,400 | 11,400 |
| Maximum `EventId` | 27,542 | 27,542 |

The maximum `EventId` exceeds the row count because SQL Server pre-allocates identity values in blocks of 10,000 for `bigint` columns; each instance restart discarded the unused block. Fabric mirrored the gaps as they were. Applications that require gapless keys need a sequence with `NO CACHE` or a different key design.

## Operational findings

- **The mirror reconnected without intervention.** The gateway targets the load balancer IP, which follows the owner through the health probe. The test did not cover a connection by virtual network name through the gateway's DNS resolution, nor a multi-subnet FCI, where the IP changes on failover.
- **Run Command returns stale results for identical requests.** Azure managed Run Command treats a PUT with an unchanged body as a no-op and returns the previous `instanceView`. A status query re-run after the failovers first returned the post-baseline counts, which looked like data loss. `Invoke-FciGuest.ps1` now adds a unique comment to every script and rejects results whose start time precedes the request.
- **Long watchers need token refresh.** Azure CLI can return a cached token close to expiry; the watcher refreshes both Fabric and SQL endpoint tokens periodically.
- **SQL Setup for an FCI requires a validated cluster.** Rule 3008 fails until `Test-Cluster` has run.
- **Installation media without internet egress.** The cluster subnet has no outbound access and public IPs are blocked by policy in the lab subscription. A temporary Marketplace SQL Server 2022 Developer VM shared its signed setup folder over SMB, the nodes copied it to `C:\FciLab\SqlMedia`, and the media VM was deleted afterwards.

## Applying the result to an on-premises FCI

A VNet data gateway reaches only sources routable from its Azure virtual network, so an on-premises FCI needs ExpressRoute or site-to-site VPN connectivity to that VNet, plus firewall rules for TCP 1433 from the gateway subnet. Without that route, the on-premises data gateway installed close to the cluster is the alternative; this lab did not test it. In both cases the gateway should target the FCI client access point, and the certificate requirement above applies.

Open points before relying on native mirroring for an FCI:

1. Microsoft's support position for this configuration.
2. Behavior with an encrypted connection and a CA-issued certificate.
3. Initial snapshot duration and steady-state throughput at production size (multi-terabyte, all required tables), which this lab does not estimate.
4. Behavior during longer outages, such as both nodes down beyond the CDC retention period, and during CDC cleanup.
5. Repeated runs, since each scenario ran once.

The [stress tests](../stress/stress-results.md) later covered repeated failovers and CDC cleanup under load; an outage longer than the CDC retention period remains untested. [On-premises validation](on-premises-validation.md) covers the gaps between this Azure lab and an on-premises installation, with a test plan.

## Reproduce

Prerequisites: the FCI from the [lab runbook](README.md) is installed, the capacity is running, and `AZURE_CONFIG_DIR` points to the authorized profile. Generated identifiers and results stay in `private/fci-<prefix>/`.

```powershell
# Allow the gateway subnet to reach SQL on both nodes, then create gateway, connection and mirror
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Firewall
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole Node2 -Phase Firewall
.\labs\fci\New-FciNativeMirror.ps1 -Prefix <prefix> -AllowUnencryptedSql

# One run: workload on the DC, watcher on the workstation (start both together)
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole DC -Phase Workload -DomainUser `
    -FirstOrderId 100000 -WorkloadSeconds 420 -WorkloadRate 10
.\labs\fci\Watch-FciNativeMirror.ps1 -Prefix <prefix> -Label planned-move -DurationSeconds 720 -AfterEventId <last event id>

# Failure injection at +150 s: planned move, or abrupt loss of the owner VM
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole Node1 -Phase Move -DomainUser
az vm stop -g <resource group> -n <owner vm> --skip-shutdown

# Evidence: landing analysis, source state and recovery log
.\labs\fci\Measure-FciLanding.ps1 -Prefix <prefix> -Label planned-move -BaseRows <processedRows before the run>
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole DC -Phase Status -DomainUser
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -HostRole DC -Phase Diagnose -DomainUser
```
