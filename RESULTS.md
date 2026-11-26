# Lab validation

## Deployment

The lab uses a dedicated Fabric F2 capacity and SQL Server 2022 Developer VM in Sweden Central. The VM has no public IP. Azure deployed a single-member Fabric VNet data gateway in a delegated subnet. The source VM ran the workload and verified CDC through Azure VM Run Command.

North Europe had no Fabric CUs allocated for the subscription, and the Azure VM control plane rejected the candidate VM sizes there. Sweden Central had enough Fabric quota and accepted the SQL VM. Check [regional Fabric quota](https://learn.microsoft.com/en-us/fabric/enterprise/fabric-quotas) and VM size availability before repeating the deployment.

## Source CDC baseline

Three cycles on SQL Server captured 12 committed changes and retained three orders. The probe queried CDC once per second.

| Operation | Samples | Median | p95 |
|---|---:|---:|---:|
| Insert | 6 | 5.027 s | 5.106 s |
| Update | 3 | 5.045 s | 5.069 s |
| Delete | 3 | 5.028 s | 5.044 s |

These values measure source capture visibility. The Fabric SQL analytics endpoint is measured separately.
