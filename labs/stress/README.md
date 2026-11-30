# Stress tests: AG and FCI under sustained load

These tests repeat the AG and FCI failover scenarios under a heavy, continuous write load on deliberately small instances. They check whether native Fabric mirroring stays complete and consistent when the source runs close to its limits, and how each high-availability design behaves while Fabric is already behind.

- [Results](stress-results.md): calibration, sustained load, failover scenarios and conclusions.

## Test design

| Choice | Reason |
|---|---|
| Standard_D2s_v5 SQL VMs (2 vCPU, 8 GiB) and an F2 capacity | The smallest non-burstable sizes already used by both labs. B-series VMs were excluded because exhausted CPU credits would cause failures unrelated to mirroring. |
| Premium SSD P15 for the database files on both topologies | The AG replicas keep data and log on their P15 OS disk; the FCI uses a shared P15 disk (`maxShares` 2). |
| Full recovery model, log backup every minute | Matches production practice and keeps log growth realistic; the backup goes to `NUL` because restore is out of scope. |
| Load generator on the domain controller | A multithreaded .NET client that records commit latency, client outages and server metrics every 5 s. The DC stayed at or below 50% CPU in every 5-minute window (Azure Monitor), so the client does not limit the test. |
| Target load at about 70% of the weaker topology's sustainable rate | Failures must come from failover and mirroring behavior, not from a saturated source. |

### Fairness caveats

- Disk bursting: Premium SSD bursting is [not available on shared disks](https://learn.microsoft.com/en-us/azure/virtual-machines/disks-shared#premium-ssd). The FCI disk stays at the P15 baseline (1,100 IOPS, 125 MBps), while the AG OS disks can burst to 3,500 IOPS for up to 30 minutes. The target load was therefore chosen from the FCI calibration, and both topologies stayed below 1,100 IOPS on average in the sustained and planned runs. The catch-up after the loss of the AG primary averaged 1,772 IOPS.
- Host caching: the AG OS disks use ReadWrite host caching; the FCI shared disk does not support host caching. SQL Server writes the log with write-through (FUA), so the effect concentrates on data-file reads, which grow with the CDC change tables ([Change tables and the FCI shared disk](stress-results.md#change-tables-and-the-fci-shared-disk)).
- Commit path: the AG primary waits for the synchronous secondary to harden the log (`HADR_SYNC_COMMIT`), which the FCI does not do. This cost belongs to the AG design and is part of the comparison.

## Workload

Each transaction calls `dbo.ApplyOrderBatch` from [stress.sql](stress.sql):

1. Inserts a block of new orders (20 rows by default).
2. Updates the previous block of the same stream to `Paid`.
3. Deletes a quarter of the block before that.
4. Inserts one `dbo.LoadEvents` row with the commit time and the physical node.

One transaction therefore produces about 46 row changes in `dbo.Orders` plus one `dbo.LoadEvents` row. An operation GUID makes retries idempotent when a commit is acknowledged during a failover. `dbo.ApplyLargeUpdate` updates every order in an ID range in a single transaction for the long-transaction scenario.

The client ([StressLoad.cs](StressLoad.cs)) runs the requested number of streams, either closed-loop or paced to a total transaction rate. It retries transient connection errors with the same GUID and records:

- per-transaction latency percentiles, retries, the longest client outage and the longest gap between commits;
- every 5 s: SQL CPU, IOPS and throughput, log write rate and latency, `WRITELOG` and `HADR_SYNC_COMMIT` waits, log use and reuse wait, CDC capture lag, AG send and redo queues, and the node that answered.

CDC capture lag is the latest `LoadEvents` commit time minus the latest `tran_end_time` in `cdc.lsn_time_mapping`.

## Fabric-side measurement

[Watch-FciNativeMirror.ps1](../fci/Watch-FciNativeMirror.ps1) runs on the workstation during each test:

- `LoadEvents` latency: the first time each event row is visible through the SQL analytics endpoint minus its source commit time.
- `Orders` latency: every 100th batch becomes a probe; the watcher polls the SQL analytics endpoint every 15 s for the first surviving order row of that batch. `Orders` carries about 98% of the change volume, so its latency is the freshness an analyst sees.
- Mirroring and table status every 10 s, and final row counts and sums for parity with the source.

[Measure-FciLanding.ps1](../fci/Measure-FciLanding.ps1) splits `LoadEvents` latency into OneLake landing and SQL endpoint visibility. In `getTablesMirroringStatus`, `processedRows` for `Orders` counts net changes per batch, so it is lower than the number of row changes the source generated.

## Run

Prerequisites: both labs are configured, the mirrors are running, and `AZURE_CONFIG_DIR` points to the authorized Azure CLI profile.

[Manual setup: stress](../../docs/manual-setup/stress.md) builds the small-size FCI and AG as individual Azure CLI commands, with a diagram for each step.

```powershell
# One-time setup per topology: full recovery, log backup job, stress procedures.
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -Phase StressSetup -HostRole DC -DomainUser
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -Phase StressSetup -HostRole DC -DomainUser

# Calibration: closed-loop steps of 90 s with 1, 2, 4 and 8 streams.
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -Phase Stress -HostRole DC -DomainUser -Steps '1,2,4,8' -RowsPerTransaction 20 -WorkloadSeconds 90 -Label cal-fci-r20

# Scenarios: Sustained, Planned, Repeated, Loss (-PrimaryVm), Large (-LargeFrom/-LargeTo).
.\labs\stress\Invoke-StressTest.ps1 -Prefix <prefix> -Lab fci -Label fci-stress-planned -Scenario Planned

# Between runs, after exact parity: keep only the last 60 minutes of CDC changes. Rerun if the 25-minute
# command timeout ends a pass; the deletes commit in batches.
.\labs\fci\Invoke-FciGuest.ps1 -Prefix <prefix> -Phase CdcCleanup -HostRole Node1 -DomainUser -KeepMinutes 60
.\labs\ag\Invoke-AgGuest.ps1 -Prefix <prefix> -Phase CdcCleanup -HostRole Node1 -DomainUser -KeepMinutes 60
```

[Invoke-StressTest.ps1](Invoke-StressTest.ps1) waits until Fabric has drained earlier changes, records the baseline, starts the watcher, runs the load on the DC and injects the scenario's faults from a background job. Planned failover uses the AG `Failover` phase or the FCI `Move` phase; `Loss` powers off the primary VM without a guest shutdown (`az vm stop --skip-shutdown`, allocation kept) and starts it again after `-DownSeconds`. Results go to `private/<lab>-<prefix>/results/<label>-*` and `<label>-summary.json`.

The gateway-scaling run changed the number of VNet data gateway members with the Fabric REST API (`PATCH /v1/gateways/<id>` with `{"type":"VirtualNetwork","numberOfMemberGateways":3}`) and set it back to 1 afterwards. Each member consumes 4 CU, so on an F2 this drives the capacity into throttling within minutes; pause and resume the capacity to clear the overage.
