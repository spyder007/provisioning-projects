# Phase 1 Manual Testing Guide

## RKE2 Cluster Cycling - New Functions

This guide provides step-by-step instructions for manually testing the Phase 1 functions implemented for RKE2 cluster cycling automation.

---

## Prerequisites

### Environment Setup

1. **Load PowerShell Modules:**

```powershell
# Navigate to project directory
cd D:\ops\provisioning-projects

# Load all modules
ls *.psm1 | % { Import-Module -Name $_ -Force }
```

2. **Configure Environment Variables:**

```powershell
# Configure Auth API
$authConfig = Get-AuthApiEnvironmentVariables
Set-AuthApiEnvironmentVariables -url "your-auth-url" -clientId "your-client" -clientSecret "your-secret"

# Configure Unifi
$unifiConfig = Get-UnifiEnvironmentVariables
Set-UnifiEnvironmentVariables -url "your-unifi-url" -username "admin" -password "password"

# Configure Proxmox/RKE2
Set-PxRke2Settings `
    -nodePrefix "rke" `
    -clusterStorage "\\cloud.gerega.net\rke-info" `
    -hostTemplates '{"pxhp":999,"pmxdell":998}' `
    -baseVmUsername "ubuntu" `
    -baseVmPassword "your-password" `
    -minVmId "200" `
    -maxVmId "299" `
    -clusterNode "pxhp" `
    -clusterNodeStorage "vmthin"
```

> `hostTemplates` maps each participating Proxmox host to its own template VM ID. New nodes are
> placed on whichever host has the most CPU+memory headroom relative to its physical capacity,
> then cloned from that host's template. Because Proxmox cannot clone across hosts on local
> storage (and VM IDs are unique cluster-wide), **every participating host must have its own
> template** — provisioning hard-fails if the selected host is missing its template VM. For a
> single host, use `-hostTemplates '{"pxhp":999}'`.

3. **Test Cluster Requirements:**

- At least one running RKE2 cluster
- kubectl access configured
- Cluster kubeconfig stored in clusterStorage location
- Minimum 3 server nodes, 3 agent nodes (for full testing)

---

## Function Testing Guide

### 1. Get-PodsOnNode

**Purpose:** Query all pods running on a specific node

**Test Case 1: Basic Pod Listing**

```powershell
# Get pods on a specific node
$nodeName = "rke-nonproduction-agt-001"  # Replace with actual node
$clusterName = "nonproduction"

$pods = Get-PodsOnNode -ClusterName $clusterName -NodeName $nodeName

# Verify output
$pods | Format-Table Namespace, Name, Phase, OwnerKind
```

**Expected Results:**

- Returns array of pod objects
- Each pod has Namespace, Name, Phase, Reason, OwnerKind, DeletionTimestamp properties
- DaemonSet pods should be visible
- Pod count matches `kubectl get pods --all-namespaces --field-selector spec.nodeName=<node>` output

**Test Case 2: Empty Node**

```powershell
# Test with a newly added node that has no pods yet
$newNodeName = "rke-nonproduction-agt-999"  # Non-existent node
$pods = Get-PodsOnNode -ClusterName $clusterName -NodeName $newNodeName

# Should return empty array or error gracefully
Write-Host "Pod count: $($pods.Count)"
```

**Expected Results:**

- Returns empty array for node with no pods
- No errors thrown

---

### 2. Get-PDBBlockers

**Purpose:** Identify PodDisruptionBudgets that may block pod eviction

**Test Case 1: Check for PDB Blockers**

```powershell
$nodeName = "rke-nonproduction-agt-001"
$clusterName = "nonproduction"

$blockers = Get-PDBBlockers -ClusterName $clusterName -NodeName $nodeName

# Display results
if ($blockers.Count -gt 0) {
    Write-Host "Found $($blockers.Count) PDB blockers:"
    foreach ($blocker in $blockers) {
        Write-Host "  PDB: $($blocker.PDBName)"
        Write-Host "    Disruptions Allowed: $($blocker.DisruptionsAllowed)"
        Write-Host "    Current Healthy: $($blocker.CurrentHealthy)"
        Write-Host "    Min Available: $($blocker.MinAvailable)"
        Write-Host "    Blocked Pods: $($blocker.BlockedPods.Count)"
    }
} else {
    Write-Host "No PDB blockers found"
}
```

**Expected Results:**

- Returns array of PDB blocker objects
- Only includes PDBs with disruptionsAllowed == 0
- BlockedPods array contains pods that match the PDB

**Test Case 2: Verify Against kubectl**

```powershell
# Cross-check with kubectl
Invoke-K8Command "get pdb --all-namespaces" -clusterName $clusterName | Out-Host
```

---

### 3. Start-NodeDrainWithMonitoring

**Purpose:** Drain a node with detailed progress monitoring

**⚠️ WARNING:** This test will actually drain a node. Use a test cluster only!

**Test Case 1: Monitored Drain (Non-Production Cluster Only)**

```powershell
$nodeName = "rke-test-agt-001"  # USE TEST CLUSTER ONLY
$clusterName = "test"

# First, check what's on the node
$initialPods = Get-PodsOnNode -ClusterName $clusterName -NodeName $nodeName
Write-Host "Initial pod count: $($initialPods.Count)"

# Start monitored drain
$drainResult = Start-NodeDrainWithMonitoring `
    -ClusterName $clusterName `
    -NodeName $nodeName `
    -TimeoutMinutes 10 `
    -GracePeriodSeconds 300 `
    -IgnoreDaemonSets $true `
    -DeleteEmptyDirData $true `
    -MonitoringIntervalSeconds 30

# Check results
Write-Host "Drain Success: $($drainResult.Success)"
if (-not $drainResult.Success) {
    Write-Host "Drain Error: $($drainResult.Error)"
    Write-Host "Remaining Pods: $($drainResult.RemainingPods.Count)"
}

# Verify node is empty (except DaemonSets)
$remainingPods = Get-PodsOnNode -ClusterName $clusterName -NodeName $nodeName |
    Where-Object { $_.OwnerKind -ne "DaemonSet" }
Write-Host "Non-DaemonSet pods remaining: $($remainingPods.Count)"
```

**Expected Results:**

- Function displays progress updates every 30 seconds
- Shows evacuated pod count and percentage
- Lists remaining pods (if <= 10)
- Detects stuck terminating pods (>10 minutes)
- Identifies PDB blockers
- Returns success object with `Success = $true` when drain completes
- Node should be drained of all non-DaemonSet pods

**Test Case 2: Cleanup After Test**

```powershell
# Uncordon the node for future use
Invoke-K8Command "uncordon $nodeName" -clusterName $clusterName
```

---

### 4. Wait-K8NodeReady

**Purpose:** Wait for a Kubernetes node to reach Ready status

**Test Case 1: Wait for Existing Ready Node (Should Return Immediately)**

```powershell
$nodeName = "rke-nonproduction-agt-001"  # Already ready node
$clusterName = "nonproduction"

$ready = Wait-K8NodeReady `
    -NodeName $nodeName `
    -ClusterName $clusterName `
    -TimeoutSeconds 30 `
    -PollIntervalSeconds 5

Write-Host "Node ready: $ready"
```

**Expected Results:**

- Returns `$true` immediately (within 5 seconds)
- Displays: "Waiting for node X to be ready...ready (N seconds)"

**Test Case 2: Wait for New Node (Provision First)**

```powershell
# This requires provisioning a new node first
# Run this only if you're actively testing node provisioning

# Provision new node (this takes ~20 minutes)
$newNode = Add-PxNodeToRke2Cluster `
    -clusterName "test" `
    -dnsDomain "gerega.net" `
    -vmSize "med" `
    -nodeType "agent"

# Wait for it to be ready
if ($newNode.success) {
    $ready = Wait-K8NodeReady `
        -NodeName $newNode.machineName `
        -ClusterName "test" `
        -TimeoutSeconds 600 `
        -PollIntervalSeconds 15

    Write-Host "New node ready: $ready"
}
```

**Expected Results:**

- Function polls every 15 seconds
- Shows progress dots
- Returns `$true` when node becomes ready
- Returns `$false` if timeout reached

---

### 5. Wait-AllAgentsReady

**Purpose:** Wait for all agent nodes in a cluster to be ready

**Test Case 1: Check All Agents**

```powershell
$clusterName = "nonproduction"

$allReady = Wait-AllAgentsReady `
    -ClusterName $clusterName `
    -TimeoutMinutes 5

Write-Host "All agents ready: $allReady"
```

**Expected Results:**

- Returns `$true` if all agent nodes are Ready
- Shows count of not-ready agents during wait
- Returns `$false` if timeout reached

---

### 6. Get-UnhealthyPods

**Purpose:** Get all pods that are not in Running or Succeeded state

**Test Case 1: Check Cluster Health**

```powershell
$clusterName = "nonproduction"

$unhealthyPods = Get-UnhealthyPods -ClusterName $clusterName

Write-Host "Unhealthy pod count: $($unhealthyPods.Count)"
if ($unhealthyPods.Count -gt 0) {
    $unhealthyPods | Format-Table Namespace, Name, Phase, Reason, Message
}
```

**Expected Results:**

- Returns array of pods not in Running/Succeeded phase
- Includes pods in: Pending, Failed, Unknown, CrashLoopBackOff, etc.
- Empty array if all pods healthy

---

### 7. Test-ClusterHealth

**Purpose:** Perform comprehensive cluster health check

**Test Case 1: Full Health Check**

```powershell
$clusterName = "nonproduction"

$healthy = Test-ClusterHealth -ClusterName $clusterName
Write-Host "Cluster healthy: $healthy"
```

**Expected Results:**

- Checks cluster connectivity
- Reports node status (ready/not ready)
- Reports unhealthy pod count
- Returns `$true` if cluster is healthy
- Returns `$false` if critical issues found

**Example Output:**

```
Performing cluster health check for: nonproduction
  Cluster connectivity: OK
  All nodes ready: 9 nodes
  Pod health: OK
Cluster health check completed
```

---

### 8. Test-EtcdClusterHealth

**Purpose:** Verify etcd cluster health for RKE2 server nodes

**Test Case 1: Check Etcd Health**

```powershell
$clusterName = "nonproduction"

$etcdHealthy = Test-EtcdClusterHealth -ClusterName $clusterName
Write-Host "Etcd healthy: $etcdHealthy"
```

**Expected Results:**

- Identifies all server/control-plane nodes
- Warns if less than 3 server nodes (no HA)
- Reports server node ready status
- Returns `$true` if all server nodes ready
- Returns `$false` if any server node not ready

---

### 9. Get-ProxmoxStorageCapacity

**Purpose:** Get storage capacity information from Proxmox

**Test Case 1: Check Storage Capacity**

```powershell
$proxmoxNode = "pxhp"
$storageName = "vmthin"

$capacity = Get-ProxmoxStorageCapacity `
    -ProxmoxNode $proxmoxNode `
    -StorageName $storageName

if ($capacity.Success) {
    Write-Host "Storage: $($capacity.StorageName) on $($capacity.Node)"
    Write-Host "Total: $($capacity.TotalGB) GB"
    Write-Host "Used: $($capacity.UsedGB) GB ($($capacity.UsedPercent)%)"
    Write-Host "Available: $($capacity.AvailableGB) GB ($($capacity.FreePercent)%)"
} else {
    Write-Host "Error: $($capacity.Error)"
}
```

**Expected Results:**

- Returns storage capacity metrics
- Success flag indicates if query worked
- All values should be positive numbers
- Percentages should sum to 100%

**Test Case 2: Test Multiple Storage Pools**

```powershell
$storagePools = @("vmthin", "vmthin2", "vmthin3")

foreach ($pool in $storagePools) {
    $capacity = Get-ProxmoxStorageCapacity -ProxmoxNode "pxhp" -StorageName $pool
    if ($capacity.Success) {
        Write-Host "$pool : $($capacity.FreePercent)% free"
    }
}
```

---

### 10. Test-ClusterReadyForCycling

**Purpose:** Pre-flight validation before starting cluster cycling

**Test Case 1: Comprehensive Pre-Flight Check**

```powershell
$clusterName = "nonproduction"

$ready = Test-ClusterReadyForCycling `
    -ClusterName $clusterName `
    -MinServerCount 3 `
    -MinAgentCount 3 `
    -MinStoragePercentFree 25 `
    -CheckUnifiApi $true

Write-Host "Cluster ready for cycling: $ready"
```

**Expected Results:**

- Runs 7 validation checks:
  1. Cluster connectivity
  2. Node count minimums
  3. No cordoned nodes
  4. Proxmox storage capacity
  5. Unifi API availability
  6. Unhealthy pods check
  7. Etcd cluster health
- Displays detailed results for each check
- Returns `$true` if all critical checks pass
- Returns `$false` if any critical check fails

**Example Output:**

```
=== Pre-Flight Validation for Cluster Cycling: nonproduction ===

1. Checking cluster connectivity...
   PASS: Cluster is accessible

2. Checking node counts...
   Server nodes: 3 (minimum: 3)
   Agent nodes: 6 (minimum: 3)
   PASS: Sufficient server nodes
   PASS: Sufficient agent nodes

3. Checking for cordoned nodes...
   PASS: No cordoned nodes

4. Checking Proxmox storage capacity across cluster nodes...
   Checking 1 Proxmox node(s): pxhp
   ...

=== Pre-Flight Validation Summary ===
PASS: Cluster is ready for cycling
```

---

### 11. Get-ClusterCyclingStatus

**Purpose:** Get comprehensive status during cycling operations

**Test Case 1: View Cluster Status**

```powershell
$clusterName = "nonproduction"

Get-ClusterCyclingStatus -ClusterName $clusterName
```

**Expected Results:**

- Displays node status table (Name, Status, Age, Roles, Cordoned)
- Shows unhealthy pod count and details
- Lists PodDisruptionBudgets with 0 disruptions allowed
- Shows cluster capacity (CPU, Memory)
- Displays recent cluster events (last 10)

---

### 12. Get-DrainBlockersDiagnostics

**Purpose:** Diagnose why a node drain is stuck or failing

**Test Case 1: Diagnose Stuck Drain**

```powershell
$clusterName = "test"
$nodeName = "rke-test-agt-001"  # Node that's stuck draining

Get-DrainBlockersDiagnostics -ClusterName $clusterName -NodeName $nodeName
```

**Expected Results:**

- Lists all remaining pods on node
- Categorizes pods by phase (Running, Terminating, etc.)
- Identifies terminating pods with timestamps
- Shows pod finalizers (if present)
- Identifies PodDisruptionBudgets blocking eviction
- Lists pods with local storage (emptyDir, hostPath)
- Provides remediation suggestions with kubectl commands

**Example Output:**

```
=== Drain Blockers Diagnostics: rke-test-agt-001 ===

--- Pods Remaining on Node ---
Total pods remaining: 5
  Running: 3 pods
  Terminating: 2 pods

--- Terminating Pods (May Be Stuck) ---
  Pod: default/my-app-xyz
    Deletion Timestamp: 2026-01-28T...
    Grace Period: 300s
    Finalizers: kubernetes.io/pvc-protection
    Pod has finalizers that may be preventing deletion

--- PodDisruptionBudgets Blocking Eviction ---
  PDB: default/my-app-pdb
    Disruptions Allowed: 0
    Current Healthy: 2
    Min Available: 2
    Affected Pods: 1

=== Suggested Remediation ===
1. Force delete stuck terminating pods:
   kubectl --kubeconfig <config> delete pod my-app-xyz -n default --force --grace-period=0

2. Temporarily adjust PodDisruptionBudgets:
   kubectl --kubeconfig <config> patch pdb my-app-pdb -n default -p '{"spec":{"minAvailable":0}}'
```

---

### 13. Remove-NodeFromPxRke2Cluster (Updated with -SkipDrain)

**Purpose:** Remove node with optional drain skip and monitoring

**⚠️ WARNING:** This test will actually remove a node. Use a test cluster only!

**Test Case 1: Standard Removal with Monitoring**

```powershell
$machineName = "rke-test-agt-999"  # TEST CLUSTER ONLY
$clusterName = "test"

Remove-NodeFromPxRke2Cluster `
    -machineName $machineName `
    -clusterName $clusterName `
    -useUnifi $true `
    -MonitorDrain `
    -DrainTimeoutMinutes 20
```

**Expected Results:**

- Cordons node
- Drains node with monitoring
- Shows drain progress updates
- Updates cluster DNS records
- Deletes node from Kubernetes
- Removes VM from Proxmox
- Cleans up Unifi client entry

**Test Case 2: Removal with Skip Drain (Already Drained)**

```powershell
# First cordon and drain manually
Invoke-K8Command "cordon $machineName" -clusterName $clusterName
Invoke-K8Command "drain $machineName --ignore-daemonsets --delete-emptydir-data" -clusterName $clusterName

# Then remove without re-draining
Remove-NodeFromPxRke2Cluster `
    -machineName $machineName `
    -clusterName $clusterName `
    -SkipDrain `
    -useUnifi $true
```

**Expected Results:**

- Skips cordon and drain steps
- Proceeds directly to node deletion
- VM removal
- DNS cleanup

---

## Integration Testing Scenarios

### Scenario 1: Add and Remove Test Agent

**Purpose:** Full lifecycle test of node provisioning and removal

```powershell
$clusterName = "test"
$dnsDomain = "gerega.net"

# 1. Pre-flight check
Write-Host "=== Pre-Flight Check ==="
$ready = Test-ClusterReadyForCycling -ClusterName $clusterName
if (-not $ready) {
    Write-Error "Cluster not ready for cycling"
    return
}

# 2. Provision new agent
Write-Host "`n=== Provisioning New Agent ==="
$newNode = Add-PxNodeToRke2Cluster `
    -clusterName $clusterName `
    -dnsDomain $dnsDomain `
    -vmSize "med" `
    -nodeType "agent"

if (-not $newNode.success) {
    Write-Error "Failed to provision agent"
    return
}

# 3. Wait for node to be ready
Write-Host "`n=== Waiting for Node Ready ==="
$ready = Wait-K8NodeReady `
    -NodeName $newNode.machineName `
    -ClusterName $clusterName `
    -TimeoutSeconds 600

if (-not $ready) {
    Write-Error "Node did not become ready"
    return
}

# 4. Verify node is healthy
Write-Host "`n=== Health Check ==="
Start-Sleep -Seconds 30  # Let some pods schedule
$pods = Get-PodsOnNode -ClusterName $clusterName -NodeName $newNode.machineName
Write-Host "Pods scheduled on new node: $($pods.Count)"

# 5. Remove the node
Write-Host "`n=== Removing Node ==="
Remove-NodeFromPxRke2Cluster `
    -machineName $newNode.machineName `
    -clusterName $clusterName `
    -MonitorDrain `
    -DrainTimeoutMinutes 15

# 6. Final health check
Write-Host "`n=== Final Health Check ==="
$healthy = Test-ClusterHealth -ClusterName $clusterName
Write-Host "Cluster healthy after removal: $healthy"
```

---

### Scenario 2: Simulate Agent Cycling

**Purpose:** Test the full agent cycling workflow

```powershell
$clusterName = "test"
$dnsDomain = "gerega.net"

# 1. Get current agent count
Write-Host "=== Current Agent Count ==="
$nodes = Invoke-K8CommandJson "get nodes" -clusterName $clusterName
$currentAgents = $nodes.items | Where-Object {
    $_.metadata.labels.'kubernetes.io/role' -eq "agent"
}
Write-Host "Current agent count: $($currentAgents.Count)"

# 2. Provision same number of new agents
Write-Host "`n=== Provisioning New Agents ==="
$newAgents = @()
for ($i = 0; $i -lt $currentAgents.Count; $i++) {
    Write-Host "Provisioning agent $($i + 1) of $($currentAgents.Count)..."

    $newNode = Add-PxNodeToRke2Cluster `
        -clusterName $clusterName `
        -dnsDomain $dnsDomain `
        -vmSize "med" `
        -nodeType "agent"

    if ($newNode.success) {
        $newAgents += $newNode

        # Wait for node ready before provisioning next
        Wait-K8NodeReady `
            -NodeName $newNode.machineName `
            -ClusterName $clusterName `
            -TimeoutSeconds 600

        # Small delay between provisions
        Start-Sleep -Seconds 60
    }
}

# 3. Wait for all new agents ready
Write-Host "`n=== Waiting for All New Agents ==="
Wait-AllAgentsReady -ClusterName $clusterName -TimeoutMinutes 5

# 4. Cordon old agents
Write-Host "`n=== Cordoning Old Agents ==="
$oldAgents = Get-Rke2AgedNodes -clusterName $clusterName -maxAgeDays 1
foreach ($agent in $oldAgents) {
    Write-Host "Cordoning: $agent"
    Invoke-K8Command "cordon $agent" -clusterName $clusterName
}

# 5. Wait for workloads to stabilize
Write-Host "`n=== Waiting for Workloads to Stabilize ==="
Start-Sleep -Seconds 300  # 5 minutes

# 6. Drain and remove old agents (one at a time)
Write-Host "`n=== Draining and Removing Old Agents ==="
foreach ($agent in $oldAgents) {
    Write-Host "`nProcessing agent: $agent"

    # Check pods on node
    $pods = Get-PodsOnNode -ClusterName $clusterName -NodeName $agent
    Write-Host "Pods to evacuate: $($pods.Count)"

    # Remove with monitoring
    Remove-NodeFromPxRke2Cluster `
        -machineName $agent `
        -clusterName $clusterName `
        -MonitorDrain `
        -DrainTimeoutMinutes 20

    # Health check after each removal
    $healthy = Test-ClusterHealth -ClusterName $clusterName
    Write-Host "Cluster healthy: $healthy"

    # Delay before next
    Start-Sleep -Seconds 180
}

# 7. Final validation
Write-Host "`n=== Final Validation ==="
Get-ClusterCyclingStatus -ClusterName $clusterName
```

---

## Troubleshooting

### Common Issues

#### 1. Function Not Found

**Error:** `The term 'Get-PodsOnNode' is not recognized`

**Solution:**

```powershell
# Reload modules
ls *.psm1 | % { Import-Module -Name $_ -Force }
```

#### 2. Cluster Connection Failed

**Error:** `Cluster test does not exist or is not configured`

**Solution:**

```powershell
# Verify kubeconfig exists
$rke2Settings = Get-PxRke2Settings
Test-Path "$($rke2Settings.clusterStorage)/$clusterName/remote.yaml"

# Test kubectl access manually
kubectl --kubeconfig="$($rke2Settings.clusterStorage)/$clusterName/remote.yaml" get nodes
```

#### 3. Drain Timeout

**Error:** Drain times out or gets stuck

**Solution:**

```powershell
# Use diagnostics to identify blockers
Get-DrainBlockersDiagnostics -ClusterName $clusterName -NodeName $nodeName

# Force delete stuck pods if needed
kubectl delete pod <pod-name> -n <namespace> --force --grace-period=0
```

#### 4. Storage Capacity Check Fails

**Error:** `Storage is reporting zero capacity`

**Solution:**

```powershell
# Check if storage is active on the node
# This may indicate storage is not mounted or accessible
# Verify in Proxmox UI that storage is enabled for the node
```

---

## Test Checklist

Use this checklist to track testing progress:

- [ ] Get-PodsOnNode - Basic pod listing
- [ ] Get-PodsOnNode - Empty node
- [ ] Get-PDBBlockers - Check for blockers
- [ ] Start-NodeDrainWithMonitoring - Monitored drain (test cluster)
- [ ] Wait-K8NodeReady - Existing ready node
- [ ] Wait-AllAgentsReady - Check all agents
- [ ] Get-UnhealthyPods - Check cluster health
- [ ] Test-ClusterHealth - Full health check
- [ ] Test-EtcdClusterHealth - Check etcd
- [ ] Get-ProxmoxStorageCapacity - Single storage pool
- [ ] Get-ProxmoxStorageCapacity - Multiple pools
- [ ] Test-ClusterReadyForCycling - Comprehensive pre-flight
- [ ] Get-ClusterCyclingStatus - View status
- [ ] Get-DrainBlockersDiagnostics - Diagnose issues
- [ ] Remove-NodeFromPxRke2Cluster - Standard removal (test cluster)
- [ ] Remove-NodeFromPxRke2Cluster - Skip drain (test cluster)
- [ ] Integration Test - Add and remove test agent
- [ ] Integration Test - Simulate agent cycling (if resources permit)

---

## Next Steps

After completing manual testing:

1. Document any issues found in testing
2. Update functions based on test results
3. Proceed to Phase 2: Pipeline Development
4. Consider automating these tests using Pester framework

---

**Document Version:** 1.0
**Last Updated:** 2026-01-28
**Related:** `rke2-cluster-cycling-automation-plan.md` Phase 1
