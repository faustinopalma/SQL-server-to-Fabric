# Lab validation

## Deployment

The lab uses a dedicated Fabric F2 capacity and SQL Server 2022 Developer VM in Sweden Central. The VM has no public IP. Azure deployed a single-member Fabric VNet data gateway in a delegated subnet. The source VM ran the workload and verified CDC through Azure VM Run Command.

North Europe had no Fabric CUs allocated for the subscription, and the Azure VM control plane rejected the candidate VM sizes there. Sweden Central had enough Fabric quota and accepted the SQL VM. Check [regional Fabric quota](https://learn.microsoft.com/en-us/fabric/enterprise/fabric-quotas) and VM size availability before repeating the deployment.

The dedicated mirror login passed the source TCP and CDC access checks. The gateway's encrypted SQL connection was created successfully, but native mirroring stopped with an authentication error. Changing the Fabric connection to `NotEncrypted` let mirroring reach `Running`; the SQL analytics endpoint exposed `dbo.Orders`. This setting applies only to the private gateway-to-VM link carrying synthetic data. Use a trusted SQL Server TLS certificate for any production assessment. The test did not identify the precise cause of the encrypted connection failure.

## Source CDC baseline

Three cycles on SQL Server captured 12 committed changes and retained three orders. The probe queried CDC once per second.

| Operation | Samples | Median | p95 |
|---|---:|---:|---:|
| Insert | 6 | 5.027 s | 5.106 s |
| Update | 3 | 5.045 s | 5.069 s |
| Delete | 3 | 5.028 s | 5.044 s |

These values measure source capture visibility. The Fabric SQL analytics endpoint is measured separately.

## End-to-end baseline: V1 metadata sync

The initial snapshot exposed `dbo.Orders` in Fabric but incremental replication reported that the capture instance lacked net changes. The CDC capture instance was recreated with `supports_net_changes = 1`, and the mirror was restarted. `dbo.Orders` then showed `Replicating` without a table error.

With the SQL Server CDC capture interval at five seconds, the benchmark verified 12 transitions at the Fabric SQL analytics endpoint. The source and destination matched on the three retained orders and their aggregate amount. The analytical query in the repository also ran successfully against the endpoint.

| Operation | Samples | Median | p95 |
|---|---:|---:|---:|
| Insert | 6 | 46.855 s | 53.159 s |
| Update | 3 | 45.029 s | 52.481 s |
| Delete | 3 | 52.302 s | 100.417 s |

With six insert samples and three samples per other operation, the reported p95 equals the maximum for every operation. Use more cycles for a stable tail estimate. These timings include the SQL endpoint's visibility lag and do not establish the replication-only delay in OneLake.

## Metadata sync V2 with five-second CDC

The preview migration preflight found `dbo.Orders` eligible. The endpoint reported V2 after migration, with no table failures. With the capture interval unchanged, the benchmark again verified 12 transitions and matched the final source and destination count and amount.

| Operation | Samples | Median | p95 |
|---|---:|---:|---:|
| Insert | 6 | 59.526 s | 60.419 s |
| Update | 3 | 59.863 s | 60.049 s |
| Delete | 3 | 59.989 s | 90.431 s |

V2 had higher medians than V1 for all three operations in these runs. Its slowest observed delete was faster than V1's. The sequential runs and small samples do not establish a general performance difference between the two versions.

## Metadata sync V2 with one-second CDC

The first tuning attempt exposed a race: SQL Server Agent accepted the capture-job stop request but refused an immediate start because the job was still running. The benchmark now waits for the current Agent session to report that the job has stopped before restarting it. The retry confirmed the one-second interval and passed all 12 transitions. Source and Fabric both had three retained orders totaling 76.06.

| Operation | Samples | Median | p95 |
|---|---:|---:|---:|
| Insert | 6 | 30.254 s | 60.274 s |
| Update | 3 | 29.742 s | 60.047 s |
| Delete | 3 | 30.678 s | 59.976 s |

With V2, the one-second run roughly halved p50 for every operation versus five-second CDC. The slowest insert and update still took about 60 seconds; the slowest delete fell from 90.431 to 59.976 seconds. These runs show the best observed p50s in the lab. Repeat the comparison under sustained load before attributing the improvement to the capture interval or setting a production target. The lab retains V2 and the one-second CDC interval.

## Final lab state

Before shutdown, Fabric reported the mirror `Running` and `dbo.Orders` `Replicating` without a table error. The SQL endpoint still reported V2. The SQL VM was deallocated (`PowerState/deallocated`) and the F2 capacity was suspended (`Paused`). The VM, network, gateway, workspace, and mirror were preserved for reuse.
