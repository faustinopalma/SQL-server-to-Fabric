# SQL Server FCI to Fabric Open Mirroring

This lab covers a two-node SQL Server 2022 Failover Cluster Instance (FCI) in a single site. It tests whether the same Fabric Open Mirroring item catches up after the SQL instance moves to the other node. The [topology comparison](../../docs/mirroring-topologies.md) is background reading. Availability Group deployments and cross-site disaster recovery are outside the scope of this lab.

The reference workload is a multi-terabyte SQL Server 2022 Enterprise database serving a Windows business application and downstream BI. The lab uses SQL Server 2022 Developer and a small synthetic workload to exercise the FCI, CDC publisher, and analytical queries. It does not estimate full-load duration, storage throughput, or recovery times for the reference workload.

See [partner compatibility](partner-compatibility.md) for commercial CDC publishers and the acceptance gate for SQL Server 2022 FCI. See [publisher requirements](publisher-requirements.md) for the functions and performance targets of the enterprise publisher.

## Architecture

```text
SQL Server 2022 FCI (two Windows nodes, shared SQL disk)
                 |
         Virtual SQL name :1433
                 |
     External CDC publisher (single writer)
                 |
         HTTPS to Fabric landing zone
                 |
       Open Mirroring -> OneLake -> SQL analytics endpoint
```

In Azure, the SQL name resolves to a private Standard Load Balancer IP. WSFC responds to the probe on the node that owns the SQL role. All VMs have private NICs. The isolated lab domain controller also hosts the file-share witness; production environments should place these services according to their own failure domains and access policies. Use an account with rights to deploy Azure resources and create Fabric workspace items.

Fabric's [native SQL Server connector excludes FCIs](https://learn.microsoft.com/en-us/fabric/mirroring/sql-server-limitations). This lab uses Open Mirroring. SQL Server Agent and the CDC jobs move with the instance; the external publisher reconnects to the virtual name and resumes from its own durable checkpoint. The publisher needs inbound access to neither SQL nor Windows from the internet: it initiates SQL on the private network and HTTPS to OneLake.

## Provision and configure

Run the orchestration in PowerShell 7 on Windows. Set `AZURE_CONFIG_DIR` to the authorized Azure CLI profile and sign in to the intended subscription.

1. Run `.\labs\fci\New-FciInfrastructure.ps1 -Prefix <unique-prefix>`. This provisions a VNet, a domain-controller VM, two SQL-node VMs, a managed shared disk, an availability set, and an internal load balancer. The default provisions explicit egress via NAT Gateway. `-UseDefaultOutbound` can provision the infrastructure without a public egress IP, but nodes behind the Standard internal load balancer still need explicit egress to reach public endpoints. Verify that the publisher's host can reach OneLake over HTTPS.
2. With `Invoke-FciGuest.ps1 -Prefix <unique-prefix>`, run `-HostRole DC -Phase Domain`, restart the DC, then run `-HostRole DC -Phase Accounts`. Run `-Phase Join` for `Node1` and `Node2`, then restart both nodes.
3. Run `-HostRole Node1 -Phase Cluster -DomainUser`, followed by `-HostRole DC -Phase Witness`. Stage an official SQL Server 2022 Developer ISO at `C:\FciLab\SqlMedia` on both nodes, using approved private transfer. If it is staged on the DC, `-HostRole DC -Phase ShareMedia` exposes it to the lab administrator, and `-Phase CopyMedia -DomainUser` on each node copies it and verifies its hash. Run `-HostRole Node1 -Phase Install -DomainUser` and then `-HostRole Node2 -Phase AddNode -DomainUser`. If Setup requests a restart, restart the affected node before proceeding.
4. Run `-HostRole Node1 -Phase Endpoint -DomainUser` to configure the FCI probe. Then run `-HostRole DC -Phase Initialize -DomainUser` to create the synthetic database and enable CDC over the SQL virtual name.
5. Resume the capacity with `.\labs\fci\Set-FciPower.ps1 -Prefix <unique-prefix> -Action Start -CapacityOnly`. Run `.\labs\fci\New-FciMirror.ps1 -Prefix <unique-prefix>` to create an Open Mirroring item in a separate workspace on that capacity. In **Fabric > FCI lab workspace > FciOrders**, copy the landing zone URL and verify permissions for the publisher. Keep deployment identifiers and credentials under the Git-ignored `private` directory.
6. Follow the [publisher instructions](publisher/README.md) to publish the initial snapshot and persist its CDC boundary with the synthetic workload paused. Start mirroring once the initial landing files are ready, and verify `dbo.Orders` is queryable through the Fabric SQL analytics endpoint. Keep the publisher polling for the failover tests.

## Validation status

| Check | Result |
|---|---|
| Azure infrastructure | Three VMs provisioned; the shared disk was attached to both SQL nodes. The domain promotion command reported success. |
| Fabric destination | A separate Open Mirroring item was created with an analytics endpoint in `Success` and mirroring in `Initialized`, awaiting data. |
| Publisher | Local tests passed, including a simulated abrupt process exit after upload and before checkpoint advancement. The tests did not use live SQL Server or Fabric. |
| FCI installation | Blocked before SQL Setup: the official SQL Server 2022 Developer download bootstrap reported that its version was no longer supported. The SQL-node download attempts also lacked egress behind the internal load balancer. |
| Live failovers and analytical parity | Pending. Resume with official SQL Server 2022 Developer installation media and verified publisher egress, then run the checks below. |

Azure rejected public IP provisioning in this subscription, including an explicit ARM request, so the infrastructure was provisioned without NAT. All three FCI lab VMs were deallocated and the Fabric capacity was suspended. Resume from the existing VMs; check domain readiness and stage the ISO through private transfer. The original standalone lab and its documentation were left unchanged.

## Verify recovery with mirroring enabled

Use distinct starting order IDs for each attempt. The exercise commits inserts, updates, and deletes through the FCI virtual name, waits for each state at the Fabric endpoint, and compares final source and Fabric rows. The synthetic procedure uses stable operation IDs on retry, so an acknowledgement lost during failover cannot apply the same mutation twice.

1. **Baseline:** Run `Invoke-FciGuest.ps1 -Prefix <unique-prefix> -HostRole DC -Phase Exercise -DomainUser -FirstOrderId 100`. Confirm all transitions and the final row comparison pass.
2. **Planned move:** Start another exercise with an unused order range. Once the first transition is visible and while the exercise is still running, run `-HostRole Node1 -Phase Move -DomainUser`. Confirm the verification report contains commits on both physical nodes and that the same Fabric item stays enabled throughout.
3. **Node loss:** Restore a healthy two-node cluster. Start another exercise. Once the first transition is visible, stop the VM that owns the FCI role without a guest shutdown. Confirm WSFC moves SQL to the surviving node, the publisher resumes, and the same Fabric endpoint reflects all committed operations. Start the stopped node again after verifying the result.
4. **Publisher restart:** Stop the publisher after landing a batch but before saving its checkpoint. On restart, confirm it resumes the same batch number without adding a duplicate, and that subsequent updates and deletes reach Fabric.

Record the actual owner before and after each failure, the time from failure injection to the first successful SQL write on the surviving node, and the time until that write is queryable in Fabric. A brief interruption is expected; success means automatic recovery with the original mirror and no permanent data loss.

After testing, stop the publisher, deallocate the lab VMs using `Set-FciPower.ps1 -Action Stop`, and suspend the capacity using the same command with `-CapacityOnly` if no other lab is using it. Retained disks and network resources can still incur charges.

References: [FCI with Azure shared disks](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-azure-shared-disks-manually-configure) · [FCI load balancer](https://learn.microsoft.com/en-us/azure/azure-sql/virtual-machines/windows/failover-cluster-instance-vnn-azure-load-balancer-configure) · [Open Mirroring landing zone](https://learn.microsoft.com/en-us/fabric/mirroring/open-mirroring-best-practices).
