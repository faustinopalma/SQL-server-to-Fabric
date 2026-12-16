# Nested lab: on-premises-like FCIs on Hyper-V

This lab runs two SQL Server failover cluster instances on Hyper-V guests inside one Azure VM, so that the servers look like an on-premises installation: a single-subnet cluster without a load balancer, an iSCSI SAN with multipath, Active Directory with its own certificate authority, an on-premises data gateway cluster, and Azure Arc on machines that Azure sees as non-Azure servers. One FCI runs SQL Server 2022 (CDC path), the other SQL Server 2025 (change feed path with Arc and a managed identity). Both are mirrored to Fabric through the same gateway cluster.

The [design](../fci/nested-lab-design.md) explains why the lab exists and which on-premises questions it answers. The [results](results.md) report the tests. [AG of two FCIs](ag-fci.md) adds two nodes and a second SQL Server 2022 FCI, joins both 2022 FCIs in an availability group, and mirrors it from the primary and from the secondary.

![Nested Hyper-V lab with two FCIs](../../docs/fci-nested-lab.svg)

## What runs where

| Machine | vCPU / RAM | Configuration |
|---|---|---|
| `fmnst-host` (Azure) | `Standard_E16s_v5`, 1 TiB Premium SSD data disk | Windows Server 2022, Hyper-V, switches `datacenter` (internal, 192.168.50.0/24, NAT), `storage-a` and `storage-b` (private) |
| DC01 | 2 / 4 GiB | Domain `onprem.test`, DNS, enterprise root CA (AD CS), file share witness, workload client |
| SAN01 | 2 / 4 GiB | iSCSI Target Server, one portal on each storage switch, four LUNs (data and log for each FCI) |
| SQLN1, SQLN2 | 4 / 16 GiB | Failover cluster `SQLCLU`, MPIO round robin over both storage switches, Arc Connected Machine agent |
| SQLN3, SQLN4 | 4 / 16 GiB | Same cluster, nodes of `SQL22B\INST22B` only ([AG of two FCIs](ag-fci.md)) |
| GW01, GW02 | 2 / 8 GiB | On-premises data gateway, one cluster with two members |

| FCI | Network name and IP | Port | Version | Mirror |
|---|---|---|---|---|
| `SQL22\INST22` | SQL22, 192.168.50.41 | 14331 | SQL Server 2022 Developer RTM | `NestedFci22`, source type `MSSQL`, CDC |
| `SQL25\INST25` | SQL25, 192.168.50.42 | 14332 | SQL Server 2025 Developer RTM | `NestedFci25b`, source type `SqlServer2025`, change feed |
| `SQL22B\INST22B` | SQL22B, 192.168.50.43 | 14333 | SQL Server 2022 Developer RTM | Secondary replica of AG `AG22` (listener `AGL22`, 192.168.50.44, port 14334); `AgFciNativeListener`, `AgFciNativeSecondary`, `AgFciPublisher` |

Each FCI has a fixed port, a certificate for its network name issued by the domain CA, and runs under a domain service account (`svc-sql22`, `svc-sql25`). The gateway members trust the domain root, so the Fabric connections use `Encrypted` with certificate validation. Fabric authenticates to both instances with a SQL login through the gateway. The SQL Server 2025 nodes publish to OneLake with the Arc system-assigned managed identity of the node that owns the instance.

## How it is built

Everything runs from a workstation with Azure CLI signed in. No guest needs a route from the workstation.

[Manual setup: nested](../../docs/manual-setup/nested.md) gives every phase below as Azure CLI and PowerShell commands, with a diagram for each step.

1. [New-NestedHost.ps1](New-NestedHost.ps1) creates the resource group, the VNet and the host VM.
2. [Invoke-NestedHost.ps1](Invoke-NestedHost.ps1) sends one phase of [NestedHost.ps1](NestedHost.ps1) to the host as a managed Run Command running as SYSTEM. The host drives the guests through PowerShell Direct; work that needs a full domain token (cluster and SQL Setup, gateway registration) runs in a guest scheduled task. Secrets travel as protected parameters and are stored only under `private\`.
3. [New-NestedMirror.ps1](New-NestedMirror.ps1) creates the gateway connection (credentials encrypted with each member's public key) and the mirrored database; `-Server` points it at the AG listener or a replica.
4. [New-NestedPublisher.ps1](New-NestedPublisher.ps1) creates an Open Mirroring item and installs the [CDC publisher](../fci/publisher-rs/README.md) on a gateway member with its Arc identity.

```powershell
.\labs\nested\New-NestedHost.ps1
.\labs\nested\Invoke-NestedHost.ps1 -Phase HyperV        # the host restarts once
foreach ($p in 'Network','Media','BaseImage','Guests','Domain','Join','San','Cluster') { .\labs\nested\Invoke-NestedHost.ps1 -Phase $p }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Sql -Data @{ instance = '22' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Sql -Data @{ instance = '25' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Configure
.\labs\nested\Invoke-NestedHost.ps1 -Phase Initialize
.\labs\nested\Invoke-NestedHost.ps1 -Phase Arc -Secret @{ armToken = '<token>' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Gateway -Data @{ gatewayCluster = '<name>'; gatewayAppId = '<app id>'; adminObjectId = '<object id>' } -Secret @{ gatewaySecret = '<secret>'; recoveryKey = '<key>' }
.\labs\nested\New-NestedMirror.ps1 -Instance 22
.\labs\nested\New-NestedMirror.ps1 -Instance 25
```

| Phase | What it does |
|---|---|
| `HyperV`, `Network` | Hyper-V role, data disk, the three switches and NAT |
| `Media` | Windows Server 2022 evaluation ISO, SQL Server 2022 Developer ISO, SQL Server 2025 Developer ISO (through the download bootstrapper), gateway installer, Arc agent, PowerShell 7 |
| `BaseImage`, `Guests` | A base VHDX applied from the ISO, one differencing disk with an unattend file per guest, static addresses on each switch |
| `Domain`, `Join` | Forest, service accounts, enterprise root CA with WebServer enrollment for computers, domain join |
| `San` | iSCSI target and LUNs, MPIO on both nodes, two sessions per node |
| `Cluster` | Validation, cluster with one subnet, storage networks excluded from client traffic, file share witness |
| `Sql` | `InstallFailoverCluster` on SQLN1 and `AddNode` on SQLN2 for one instance |
| `Configure` | Fixed port, firewall, domain certificate for each network name, SQL Server Browser on |
| `Initialize` | Database `FciMirrorLab` from [source22.sql](source22.sql) or [source25.sql](source25.sql), Fabric login and grants |
| `Arc` | IMDS block and Arc onboarding of SQLN1 and SQLN2 |
| `Gateway` | Gateway install and cluster registration with a service principal |
| `Workload`, `Parity` | Synthetic transactions from DC01 through the network names ([NestedWorkload.ps1](NestedWorkload.ps1)); source aggregates for the parity check |
| `Fault` | Fault steps from the host: `move`, `crash` (power off the owner), `nicoff`, `storageoff`, `sanreset`, `gwstop` |
| `Scenario` | Server-side states for the [connection tests](results.md#test-8-connection-creation-through-the-on-premises-gateway) on `SQL22\INST22`, listed in the next table |
| `Ag` | Availability group `AG22` over the two SQL Server 2022 FCIs: `owners`, `hadr`, `endpoints`, `database`, `create`, `seed`, `listener`, `cdcjobs`, `failover:<22\|22B>`, `reseed`, `status` ([AG of two FCIs](ag-fci.md#build)) |
| `Publisher` | CDC publisher on a guest as a SYSTEM scheduled task: `install`, `restart`, `stop`, `logs` |
| `Exec`, `Status` | Diagnosis |

| Scenario step | Effect |
|---|---|
| `principals`, `windb` | Domain account `ONPREM\fabric-win` with a login and CDC read access, SQL login `fabric_nouser` without a database user, CDC database `FciWinAuth` for a mirror with Windows authentication |
| `openbrowser`, `closebrowser` | Opens or closes UDP 1434 (SQL Server Browser) on both nodes |
| `blockport`, `unblockport` | Blocks or allows the instance's TCP port from the gateway members |
| `gwoff`, `gwon` | Stops or starts the gateway service on both members |
| `selfsigned` | Moves the domain certificate to the `LabParked` store and clears the configured certificate, so SQL Server generates a self-signed one |
| `winonly`, `strict` | Windows authentication only; Force Strict Encryption |
| `restore` | Domain certificate back in place, mixed authentication, encryption not forced |
| `trustsql:<pattern>` | Sets `SqlTrustedServers` in the gateway configuration on both members (`trustsql:` clears it) and restarts the gateway service |
| `tlsprobe` | From GW01, connects with and without certificate validation |
| `audit:on\|show\|off` | Logon trigger recording, for every gateway connection, the login, the authentication scheme, the application name and whether the connection is encrypted |
| `insert:<n>`, `errorlog:<minutes>` | Inserts through an admin connection that trusts the certificate; login failures and certificate messages from the error log |

The SQL Server 2025 managed identity needs steps that no phase automates yet, because the documented Azure path fails on an FCI; see [results](results.md#sql-server-2025-identity-on-an-fci).

## Run a test

```powershell
.\labs\nested\Invoke-NestedHost.ps1 -Phase Workload -Data @{ instance = '22,25'; seconds = 1800; rate = 10 } -TimeoutMinutes 60
.\labs\fci\Watch-FciNativeMirror.ps1 -Prefix fmnst -Lab nested -MirrorFile mirror22.json -Label run1 -AfterEventId <last event> -DurationSeconds 2400
.\labs\nested\Invoke-NestedHost.ps1 -Phase Fault -Data @{ steps = 'wait:300,move:SQLN2,wait:300,crash:120' }
.\labs\nested\Invoke-NestedHost.ps1 -Phase Parity -Data @{ instance = '22,25' }
```

Each workload operation is one transaction that changes `dbo.Orders` and appends to `dbo.LoadEvents` the committing node and the commit time. The watcher polls the mirrored `LoadEvents` through the SQL analytics endpoint, so each event yields one commit-to-visibility latency, and at the end it compares row counts and sums with the source.

Connection tests set a server-side state, then create and delete Fabric connections through the gateway cluster with the connection test the portal runs. [Test-GatewayConnection.ps1](Test-GatewayConnection.ps1) holds the case catalog (server name forms, logins, encryption) and appends each outcome with the per-member error to `private\nested-fmnst\connection-tests\results.jsonl`. [New-NestedMirror.ps1](New-NestedMirror.ps1) also creates test mirrors with `-Database`, `-Tag`, `-CredentialType Windows` and `-Encryption NotEncrypted`.

```powershell
.\labs\nested\Invoke-NestedHost.ps1 -Phase Scenario -Data @{ steps = 'selfsigned,audit:on' }
.\labs\nested\Test-GatewayConnection.ps1 -Case fqdn,fqdnplain,named,node1,windows -State selfsigned
.\labs\nested\Invoke-NestedHost.ps1 -Phase Scenario -Data @{ steps = 'audit:show,audit:off,restore' }
```

## Shut down

```powershell
az vm deallocate -g fmnst-rg -n fmnst-host
az resource invoke-action --action suspend --ids <capacity resource id>
```

The guests stop with the host and start again with it, and the cluster and the gateway members come back without intervention. After the capacity resumes, check that `lastSyncDateTime` advances on both mirrors; if it doesn't, run **Start replication** ([capacity pause](results.md#capacity-pause)).

## Build quirks

| Symptom | Cause and fix |
|---|---|
| A named FCI stays `Online Pending` after setting a fixed port | The cluster resource DLL connects to `<network name>\<instance>`, which needs SQL Server Browser. Keep Browser running on both nodes. |
| Arc refuses to onboard the guests | Through the host NAT the guests reach the host's Azure IMDS. A firewall rule blocks 169.254.169.254 and 169.254.169.253, as the [evaluation procedure](https://learn.microsoft.com/en-us/azure/azure-arc/servers/plan-evaluate-on-azure-virtual-machine) prescribes. |
| Mirror creation for SQL Server 2025 fails with "not in the range [0.0.0.0,16.x]" | Source type `MSSQL` covers 2016–2022. Use `SqlServer2025`. |
| The SQL Server 2025 download bootstrapper hangs | It needs a user profile; the `Media` phase runs it as a scheduled task under the host administrator. |
| `bcdboot` from the host fails on the base image | The host's newer `bcdboot` expects 2023 Secure Boot binaries; use the image's own `bcdboot`. |
| Gateway registration from a script | The DataGateway module (PowerShell 7) with a service principal: `Connect-DataGatewayServiceAccount` first, then `Install-DataGateway`, `Add-DataGatewayCluster` and `Add-DataGatewayClusterMember`. |
| SQL Server certificate not loaded | The private key of a CSP certificate lives in `RSA\MachineKeys`; grant the service account read on that file. |
