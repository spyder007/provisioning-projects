# Requirements

I need a more reliable process to cycle nodes with zero downtime.  I have created a number of tools to help provision new Rancher RKE2 nodes, however, I would like to cycle these nodes automatically during the evening hours on a schedule using Azure Devops pipelines.

## Current Process

The process was automated using D:\ops\ops-automation\.devops\template-clustercycle.yaml and the `pipeline-cycle-*.yaml` pipelines in D:\ops\ops-automation\.devops, however, this process does NOT reflect the new Proxmox cycling.  The current process is something like this:

1. Load all psm1 modules from D:\ops\provisioning-projects with `ls *.psm1 | % { Import-Module -Name $_ -Force }`
2. Set appropriate environment variables using modules
   1. Get-AuthApiEnvironmentVariables and Set-AuthApiEnvironmentVariables are used to configure information to get an auth token
   2. Get-UnifiEnvironmentVariables and Set-UnifiEnvironmentVariables are used to configure the Unifi IP Wrapper url
   3. Get-PxRke2Settings and Set-PxRke2Settings are used to configure some of the Proxmox Settings.  Other settings are read from a json file in the `clusterStorage` location (currently \\cloud.gerega.net\rke-info)
3. Cycle Nodes

For step three, I am current doing the following manually:

One at a time, I add new server nodes to the cluster being cycled. This is done with

```pwsh
Add-PxNodeToRke2Cluster -clusterName nonproduction -dnsDomain gerega.net -vmSize "med" -nodeType "server"
```

`nonproduction` is replaced with the cluster name.  After that, I remove the old servers using

```pwsh
Remove-NodeFromPxRke2Cluster -machineName gk-nonproduction-srv-023 -clusterName nonproduction
```

Replacing `gk-nonproduction-srv-023` with the node name, and `nonproduction` with the cluster name.

Then I add new agents to the process.

```pwsh
Add-PxNodeToRke2Cluster -clusterName nonproduction -dnsDomain gerega.net -vmSize "large" -nodeType "agent"
```

`nonproduction` is replaced with the cluster name. Once I have created the correct number of agents for the cluster, I cordon each of the old agents.  Then, one at a time, I remove them

```pwsh
Remove-NodeFromPxRke2Cluster -machineName gk-nonproduction-agt-023 -clusterName nonproduction
```

Replacing `gk-nonproduction-agt-023` with the node name, and `nonproduction` with the cluster name.

It's worth noting that `Remove-NodeFromPxRke2Cluster` will do a cordon and drain, but I always cordon all the old agents first to prevent new pods from being rescheduled on agents that are going to be cycled out.

## Current problems

1. Not all pods handle cycling with no downtime:  need to make sure that our deployments are setup for rolling deployments to alleviate issues when nodes are cordoned and drained.
2. Cordon/Drain process should be separate from node deprovisioning, to allow for zero downtime.
3. script needs to be better about monitoring pods during the cordon/drain process.
4. When provisioning new Proxmox disk I/O is an issue, as it will lock up other nodes on the storage.  This can cause unintended effects, such as making the unifi api wrapper or the identity server unavailable, because one or more cluster agents stop responding. See I/O blocking for more information.
5. When provisioning new nodes on pxhp, setting the `clusterNodeStorage` has to be handled to balance nodes between available LVM-Thin disks.  ideally, this would mean evaluating the current distribution and balancing.
6. There are sometimes failures in the API calls to Unifi when provisioning a new node: Unifi.psm1 needs to have some level of resilience
7. When making DNS entries quickly, we need to force the m5proxy DNS to update.  This sometimes requires a restart of either `nginx` and/or `systemd-networkd`
8. Provisioning relies on the unifi-ipmanager and identity-server services in the production node.

## I/0 Blocking

When I am provisioning new nodes, the process of copying the VM is causing an increse in I/O delay on the disk, one which can adversely affect other nodes on the that same disk.  I have tried some options in proxmox to throttle this, but nothing seems to throttle the disk copying when creating a new VM Clone.  I would like to do further research in this to understand how we may throttle copying to prevent excessive I/O delay.  I do not mind if the VM copy takes longer, if we can ensure no I/O delays, the process will be more stable.