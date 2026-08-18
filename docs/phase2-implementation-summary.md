# Phase 2 Implementation Summary

## Overview

Phase 2: Pipeline Development has been completed. This includes the Azure DevOps pipeline infrastructure and all required PowerShell orchestration functions.

## Files Created

### Pipeline Files (D:\ops\ops-automation\.devops)

1. **template-clustercycle-v2.yaml** (22KB)
   - Main reusable template with 4-stage architecture
   - Stages: Pre-Flight → Server Cycling → Agent Cycling → Post-Cycle Validation
   - Includes manual approval gates and comprehensive error handling

2. **pipeline-cycle-nonprod-v2.yaml**
   - Nonprod cluster pipeline
   - Scheduled: Sunday 8:00 PM
   - Min servers: 1, Min agents: 3
   - VM sizes: med/large

3. **pipeline-cycle-internal-v2.yaml**
   - Internal cluster pipeline
   - Scheduled: Sunday 9:00 PM
   - Min servers: 3, Min agents: 4
   - VM sizes: med/large

4. **pipeline-cycle-prod-v2.yaml**
   - Production cluster pipeline
   - Scheduled: Sunday 10:00 PM
   - Min servers: 3, Min agents: 2
   - VM sizes: med/large

5. **PIPELINE-CLUSTER-CYCLING-V2.md** (14KB)
   - Complete documentation for V2 pipelines
   - Usage guide, parameters, troubleshooting

## PowerShell Functions Implemented

### Added to Rke2-ProxmoxProvisioning.psm1

#### 1. Test-ProxmoxStorageCapacity

```powershell
Test-ProxmoxStorageCapacity -Node "pxhp" -MinFreePercent 25
```

- Tests if Proxmox storage has sufficient capacity
- Returns: HasSufficientSpace, StorageDetails, FreePercent

#### 2. Get-ClusterNodeInfo

```powershell
Get-ClusterNodeInfo -ClusterName "nonprod"
```

- Alias/wrapper for Get-ClusterInfo
- Provides consistent naming with pipeline expectations

#### 3. Get-ClusterCapacity

```powershell
Get-ClusterCapacity -ClusterName "nonprod"
```

- Calculates cluster CPU and memory capacity
- Returns: TotalCPU, AllocatableCPU, CPUUtilization, TotalMemory, AllocatableMemory, MemoryUtilization
- Used for post-cycle validation

#### 4. Test-ProductionServicesAvailable

```powershell
Test-ProductionServicesAvailable
```

- Tests availability of Unifi API and Identity Server
- Returns: AllAvailable, Services (with status for each)
- Used in pre-flight validation

#### 5. Invoke-Rke2ServerCycling

```powershell
Invoke-Rke2ServerCycling `
    -ClusterName "nonprod" `
    -DnsDomain "gerega.net" `
    -VmSize "med" `
    -MaxAgeDays 14 `
    -MaxConcurrentProvision 1
```

- **Main orchestration function for server cycling**
- Steps:
  1. Get old servers (> MaxAgeDays old)
  2. Provision new servers one at a time (I/O throttling)
  3. Wait for each server to be ready
  4. Validate etcd health after each addition
  5. Remove old servers one at a time
  6. Validate etcd health after each removal
- Returns: Success, ServersAdded, ServersRemoved, Error (if failed)

**Key Features:**

- Quorum protection: Never drops below 3 servers
- Extended timeouts: 20 minutes for node ready
- Sequential provisioning: 5-minute delays between operations
- Comprehensive health checks: Etcd validation after each change

#### 6. Invoke-Rke2AgentCycling

```powershell
Invoke-Rke2AgentCycling `
    -ClusterName "nonprod" `
    -DnsDomain "gerega.net" `
    -VmSize "large" `
    -MaxAgeDays 14 `
    -MaxConcurrentProvision 1
```

- **Main orchestration function for agent cycling**
- Steps:
  1. Get old agents (> MaxAgeDays old)
  2. Provision new agents sequentially (I/O throttling)
  3. Wait for each agent to be ready (10 minutes timeout)
  4. Wait for all agents to be ready (5 minutes)
  5. Cordon all old agents at once
  6. Wait 60 seconds for scheduling to stabilize
  7. Drain and remove old agents one at a time
  8. Monitor drain progress with real-time feedback
  9. Validate cluster health after each removal
- Returns: Success, AgentsAdded, AgentsRemoved, Error (if failed)

**Key Features:**

- Sequential provisioning: 1-minute delays between agents
- Real-time drain monitoring: 30-second intervals
- Pod categorization: DaemonSets, StatefulSets, Deployments, Standalone
- PDB awareness: Checks and warns about PodDisruptionBudgets
- Extended drain timeout: 30 minutes with 5-minute grace period
- Graceful failure handling: Continues despite drain issues with warnings

## Pipeline Features

### Stage 0: Pre-Flight Validation

- ✅ Cluster connectivity test
- ✅ Minimum node count validation
- ✅ Production service dependency checks (Unifi API, Identity Server)
- ✅ Proxmox storage capacity check (>25% free)
- ✅ Cluster health validation

### Stage 1: Server Cycling

- ✅ Manual approval gate
- ✅ Dry run support
- ✅ Sequential server provisioning
- ✅ Etcd health validation
- ✅ Quorum protection
- ✅ Extended timeouts

### Stage 2: Agent Cycling

- ✅ Manual approval gate
- ✅ Dry run support
- ✅ Sequential agent provisioning (I/O throttling)
- ✅ Cordon before drain
- ✅ Real-time drain monitoring
- ✅ Pod categorization and PDB awareness
- ✅ Post-drain validation

### Stage 3: Post-Cycle Validation

- ✅ Cluster health check
- ✅ Node status validation
- ✅ Unhealthy pod detection
- ✅ Cluster capacity reporting
- ✅ CPU/Memory utilization

### Stage 4: DNS Refresh

- ✅ Conditional execution (only if nodes changed)
- ✅ Nginx restart on m5proxy
- ✅ DNS cache refresh

## Pipeline Parameters

| Parameter                | Type    | Default      | Description                                   |
| ------------------------ | ------- | ------------ | --------------------------------------------- |
| `clusterName`            | string  | (required)   | Name of the cluster to cycle                  |
| `dnsDomain`              | string  | `gerega.net` | DNS domain for nodes                          |
| `serverVmSize`           | string  | `med`        | Server VM size (small, med, large)            |
| `agentVmSize`            | string  | `large`      | Agent VM size (small, med, large)             |
| `dryRun`                 | boolean | `false`      | Simulate changes without applying             |
| `maxAgeDays`             | number  | `14`         | Age threshold for cycling nodes               |
| `useStageUnifi`          | boolean | `false`      | Use staging Unifi API                         |
| `minServerCount`         | number  | `3`          | Minimum server nodes (quorum protection)      |
| `minAgentCount`          | number  | `3`          | Minimum agent nodes                           |
| `maxConcurrentProvision` | number  | `1`          | Max concurrent VM provisions (I/O throttling) |
| `skipServerCycling`      | boolean | `false`      | Skip server cycling stage                     |
| `skipAgentCycling`       | boolean | `false`      | Skip agent cycling stage                      |

## Safety Features

### I/O Throttling

- **Sequential provisioning**: Only 1 VM at a time
- **Delays between operations**:
  - Servers: 5 minutes between provisions/removals
  - Agents: 1 minute between provisions, 3 minutes between removals
- **Bandwidth limiting**: Ready for Phase 3 implementation

### Health Checks

- **Pre-flight validation**: Ensures cluster is ready before starting
- **Etcd health**: Validated after each server change
- **Cluster health**: Validated after each agent removal
- **Pod health**: Monitored during and after drains

### Quorum Protection

- **Minimum server count**: Never drops below configured minimum (3 for prod, 1 for nonprod)
- **Pre-removal checks**: Validates quorum before each server removal
- **Automatic skip**: Skips removal if would violate quorum

### Manual Approval Gates

- **Before server cycling**: User must approve to proceed
- **Before agent cycling**: User must approve to proceed
- **24-hour timeout**: Auto-reject if no action taken

### Dry Run Mode

- **Safe testing**: Simulates all operations without making changes
- **Shows planned changes**: Lists which nodes would be cycled
- **Full validation**: Runs all health checks

## Dependencies

### Phase 1 Functions (Already Implemented)

- ✅ `Add-PxNodeToRke2Cluster`
- ✅ `Remove-NodeFromPxRke2Cluster`
- ✅ `Get-Rke2AgedNodes`
- ✅ `Wait-K8NodeReady`
- ✅ `Wait-AllAgentsReady`
- ✅ `Get-UnhealthyPods`
- ✅ `Test-ClusterHealth`
- ✅ `Test-EtcdClusterHealth`
- ✅ `Get-ProxmoxStorageCapacity`
- ✅ `Test-ClusterReadyForCycling`
- ✅ `Start-NodeDrainWithMonitoring`
- ✅ `Get-PodsOnNode`
- ✅ `Get-PDBBlockers`
- ✅ `Invoke-UnifiApiWithRetry`
- ✅ `Test-UnifiApiAvailable`
- ✅ `Wait-DnsRecord`

### Phase 2 Functions (Newly Implemented)

- ✅ `Test-ProxmoxStorageCapacity`
- ✅ `Get-ClusterNodeInfo`
- ✅ `Get-ClusterCapacity`
- ✅ `Test-ProductionServicesAvailable`
- ✅ `Invoke-Rke2ServerCycling`
- ✅ `Invoke-Rke2AgentCycling`

### External Dependencies

- Proxmox API (via Proxmox-Wrapper.psm1)
- Unifi IP Manager API (via Unifi.psm1)
- kubectl (for Kubernetes operations)
- RKE2 cluster kubeconfig files
- Azure DevOps (for pipeline execution)
- SSH access to m5proxy (for DNS refresh)

## Next Steps

### Phase 3: I/O Optimization (Weeks 5-6)

1. Implement Proxmox clone bandwidth limiting (bwlimit parameter)
2. Test various bandwidth thresholds (20-80 MiB/s)
3. Implement dynamic bandwidth adjustment based on storage load
4. Add storage balancing logic
5. Monitor I/O impact during test cycles

### Phase 4: Observability (Weeks 7-8)

1. Export metrics to Grafana
2. Create cycling operations dashboard
3. Configure alerting rules
4. Implement operation logging
5. Create runbook for common issues

### Phase 5: Production Rollout (Weeks 9-10)

1. Dry run on nonprod cluster
2. Manual trigger on nonprod cluster
3. Enable nonprod schedule after 2 successful runs
4. Repeat for internal cluster
5. Repeat for production cluster
6. Monitor for 4 weeks
7. Decommission V1 pipelines

## Testing Plan

### Step 1: Dry Run Testing

```powershell
# Test in dry run mode
Run pipeline manually with dryRun: true
Review output for:
- Correct node identification
- Proper sequencing
- All health checks passing
```

### Step 2: Nonprod Pilot

```powershell
# Run full cycle on nonprod
Run pipeline manually with dryRun: false
Monitor:
- Provisioning progress
- Drain monitoring output
- Health check results
- Total execution time
```

### Step 3: Validation

```bash
# After cycle completes
kubectl get nodes  # Verify all nodes Ready
kubectl get pods --all-namespaces  # Verify no failed pods
# Check node ages (should all be < 1 day old)
```

## Known Limitations

1. **No parallel provisioning**: Sequential only for I/O safety (can be added in Phase 3)
2. **No automatic rollback**: Manual intervention required if failures occur
3. **No capacity expansion**: Maintains same node count (can be parameterized)
4. **Hardcoded delays**: Not dynamically adjusted based on conditions
5. **No bandwidth limiting yet**: Implemented in Phase 3

## References

- [RKE2 Cluster Cycling Automation Plan](./rke2-cluster-cycling-automation-plan.md)
- [Pipeline Documentation](../../ops-automation/.devops/PIPELINE-CLUSTER-CYCLING-V2.md)
- Main template: [template-clustercycle-v2.yaml](../../ops-automation/.devops/template-clustercycle-v2.yaml)

---

**Implementation Date:** 2026-01-30
**Status:** Complete
**Next Phase:** Phase 3 - I/O Optimization
