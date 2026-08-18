# RKE2 Cluster Cycling Automation Plan

## Executive Summary

This document outlines a comprehensive plan to automate RKE2 cluster node cycling with zero downtime, addressing current manual processes and known issues. The automation will run via Azure DevOps pipelines during evening hours, providing resilient node rotation while maintaining cluster availability.

**Key Goals:**

- Zero-downtime cluster cycling
- Automated scheduling via Azure DevOps pipelines
- Comprehensive health checks and diagnostics
- I/O throttling to prevent service disruption
- Resilient error handling and retry logic

---

## Current State Analysis

### Existing Infrastructure

- **PowerShell Modules:** Rke2-ProxmoxProvisioning.psm1, Proxmox-Provisioning.psm1, Proxmox-Wrapper.psm1, Unifi.psm1
- **Key Functions:** `Add-PxNodeToRke2Cluster`, `Remove-NodeFromPxRke2Cluster`, `Get-Rke2AgedNodes`
- **Packer Templates:** rke-quick template with server/agent configurations
- **Dependencies:** Unifi IP Manager, Identity Server (production cluster)

### Manual Process (Current)

1. Load PowerShell modules and set environment variables
2. Add new server nodes one at a time
3. Remove old servers individually
4. Add new agent nodes in batch
5. Cordon all old agents
6. Remove old agents one at a time

### Identified Problems

| #   | Problem                                  | Impact                          | Priority |
| --- | ---------------------------------------- | ------------------------------- | -------- |
| 1   | Pods lacking rolling deployment support  | Service disruption during drain | High     |
| 2   | Cordon/drain coupled with deprovisioning | No time for pod rescheduling    | High     |
| 3   | Insufficient pod monitoring during drain | Failed evacuations go unnoticed | High     |
| 4   | Disk I/O blocking during provisioning    | Production service outages      | Critical |
| 5   | Unbalanced storage allocation on pxhp    | Storage saturation              | Medium   |
| 6   | Unifi API call failures                  | Node provisioning failures      | Medium   |
| 7   | DNS propagation delays                   | Node join failures              | Medium   |
| 8   | Dependency on production services        | Circular dependency risk        | High     |

---

## Automation Architecture

### Phase-Based Cycling Strategy

```
┌─────────────────────────────────────────────────────────────┐
│                     CYCLING ORCHESTRATOR                     │
│            (Azure DevOps Pipeline Controller)                │
└─────────────────────────────────────────────────────────────┘
                              │
         ┌────────────────────┼────────────────────┐
         ▼                    ▼                    ▼
    ┌─────────┐         ┌─────────┐         ┌─────────┐
    │ Phase 1 │────────▶│ Phase 2 │────────▶│ Phase 3 │
    │ Prep    │         │ Servers │         │ Agents  │
    └─────────┘         └─────────┘         └─────────┘
         │                    │                    │
         ▼                    ▼                    ▼
   Diagnostics         Health Checks         Validation
```

### Pipeline Structure

**Main Pipeline:** `pipeline-cycle-cluster.yaml`

- Trigger: Scheduled (evening hours)
- Parameters: clusterName, vmSize, dryRun, maxConcurrency
- Stages: Validation → Server Cycling → Agent Cycling → Verification

**Template:** `template-clustercycle-v2.yaml`

- Reusable template for cluster cycling logic
- Integrated health checks at each step
- Rollback capability

---

## Detailed Automation Phases

### Phase 0: Pre-Flight Validation

**Purpose:** Ensure cluster health before cycling

**Steps:**

1. Verify cluster connectivity (`kubectl cluster-info`)
2. Check cluster node count meets minimum (servers >= 3, agents >= 3)
3. Validate no pending node drains
4. Check Proxmox storage capacity (>25% free)
5. Verify Unifi IP Manager availability
6. Verify Identity Server availability
7. Check for any failed pods or unschedulable workloads
8. Validate cluster-wide PodDisruptionBudgets

**Exit Criteria:**

- All health checks pass
- No critical alerts in monitoring
- Sufficient capacity for new nodes

**PowerShell Function:**

```powershell
Test-ClusterReadyForCycling -ClusterName <name> -MinServerCount 3 -MinAgentCount 3
```

---

### Phase 1: Server Node Cycling

**Purpose:** Replace control plane nodes with zero downtime

**Strategy:** Rolling replacement maintaining N+1 quorum

**Steps:**

#### 1.1 Provision New Server Nodes (Staggered)

```powershell
# Provision servers with I/O throttling
$throttleConfig = @{
    MaxConcurrentProvision = 1
    DelayBetweenProvision = 300  # 5 minutes
    StorageBalancing = $true
}

foreach ($serverIndex in 1..$NewServerCount) {
    Add-PxNodeToRke2Cluster `
        -ClusterName $ClusterName `
        -DnsDomain $DnsDomain `
        -VmSize "med" `
        -NodeType "server" `
        -ThrottleConfig $throttleConfig

    # Wait for node ready
    Wait-K8NodeReady -NodeName $newNodeName -TimeoutSeconds 2400 # with cloning copying limited, we should allow for significant time to provision the node

    # Validate etcd cluster health
    Test-EtcdClusterHealth -ClusterName $ClusterName

    # Delay before next provisioning
    Start-Sleep -Seconds $throttleConfig.DelayBetweenProvision
}
```

#### 1.2 Validate New Servers Joined

```powershell
# Verify all new servers are ready
Get-ClusterInfo -ClusterName $ClusterName -NodeType "server" |
    Where-Object { $_.Status -ne "Ready" } |
    ForEach-Object {
        Write-Error "Server $($_.Name) not ready"
        throw "Pre-removal validation failed"
    }
```

#### 1.3 Remove Old Servers (One at a Time)

```powershell
$oldServers = Get-Rke2AgedNodes -ClusterName $ClusterName -NodeType "server" -DaysOld 1

foreach ($server in $oldServers) {
    # Pre-removal validation
    $remainingServers = (Get-ClusterInfo -ClusterName $ClusterName -NodeType "server").Count - 1
    if ($remainingServers -lt 3) {
        throw "Cannot remove server: Would violate quorum (min 3 servers)"
    }

    # Remove with monitoring
    Remove-NodeFromPxRke2Cluster `
        -MachineName $server.Name `
        -ClusterName $ClusterName `
        -MonitorDrain $true `
        -DrainTimeoutMinutes 15

    # Validate cluster after removal
    Test-EtcdClusterHealth -ClusterName $ClusterName

    # Delay before next removal
    Start-Sleep -Seconds 300
}
```

**Key Improvements:**

- I/O throttling via staggered provisioning
- Etcd health validation after each change
- Quorum protection (never drop below 3 servers)
- Extended drain timeout with monitoring

---

### Phase 2: Agent Node Cycling

**Purpose:** Replace worker nodes without workload disruption

**Strategy:** Provision all new agents, cordon old agents, drain one at a time

**Steps:**

#### 2.1 Calculate Required Agent Count

```powershell
$currentAgents = Get-ClusterInfo -ClusterName $ClusterName -NodeType "agent"
$targetAgentCount = $currentAgents.Count

# Account for workload growth (optional: read from cluster config)
$scaleFactor = 1.0  # Can be > 1.0 for capacity expansion
$newAgentCount = [Math]::Ceiling($targetAgentCount * $scaleFactor)
```

#### 2.2 Provision New Agents (Sequential with I/O Throttling)

**Strategy:** Provision agents one at a time to minimize I/O impact. Since cycling runs overnight and clusters are cycled separately, a 3-4 hour agent provisioning phase is acceptable.

```powershell
# Sequential provisioning configuration (safest for I/O)
$throttleConfig = @{
    MaxConcurrentProvision = 1   # One agent at a time (prevents I/O saturation)
    DelayBetweenProvision = 60   # 1 minute between provisions (allows storage to stabilize)
    StorageBalancing = $true
}

# Get dynamic bandwidth limit based on current storage load
$bwLimit = Get-DynamicCloneBandwidthLimit -Node "pxhp" -Storage "vmthin"
Write-Output "Using bandwidth limit: $([Math]::Round($bwLimit/1024, 1)) MiB/s"

# Provision agents sequentially
for ($i = 0; $i -lt $newAgentCount; $i++) {
    Write-Output "Provisioning agent $($i + 1) of $newAgentCount..."

    # Select balanced storage for this agent
    $selectedStorage = Get-BalancedStoragePool -ProxmoxNode "pxhp"

    # Provision with explicit bandwidth limit
    Add-PxNodeToRke2Cluster `
        -ClusterName $ClusterName `
        -DnsDomain $DnsDomain `
        -VmSize "large" `
        -NodeType "agent" `
        -ClusterNodeStorage $selectedStorage `
        -CloneBandwidthLimitKiBs $bwLimit

    # Wait for node to be ready before provisioning next one
    $latestAgent = Get-ClusterInfo -ClusterName $ClusterName -NodeType "agent" |
        Sort-Object Age | Select-Object -First 1

    Wait-K8NodeReady -NodeName $latestAgent.Name -TimeoutSeconds 600

    # Short delay before next provision (allows storage I/O to stabilize)
    if ($i -lt $newAgentCount - 1) {
        Write-Output "Waiting $($throttleConfig.DelayBetweenProvision) seconds before next provision..."
        Start-Sleep -Seconds $throttleConfig.DelayBetweenProvision
    }
}

# Final validation: all new agents are ready
Write-Output "Validating all agents are ready..."
Wait-AllAgentsReady -ClusterName $ClusterName -TimeoutMinutes 5
```

**Time Estimates (per agent @ 30 MiB/s):**

- Clone time: ~30 minutes
- Node join + validation: ~10 minutes
- Delay between provisions: 2 minute
- **Total per agent: ~32 minutes**
- **6 agents: ~192 minutes (2.1 hours)**

**Note on Parallel Provisioning:**
Do not implement parallel provisioning. Our storage cannot handle more than 30 MiB/s.

Parallel provisioning (2+ agents simultaneously) can be enabled after testing confirms storage can handle the aggregate bandwidth:

- 2 agents @ 30 MiB/s = 60 MiB/s total
- This saves time but increases I/O risk
- **Only enable after I/O testing proves safe**

#### 2.3 Cordon Old Agents (All at Once)

```powershell
$oldAgents = Get-Rke2AgedNodes -ClusterName $ClusterName -NodeType "agent" -DaysOld 1

# Cordon all old agents to prevent new pod scheduling
foreach ($agent in $oldAgents) {
    Invoke-K8Command -ClusterName $ClusterName -Command "cordon $($agent.Name)"
    Write-Output "Cordoned: $($agent.Name)"
}

# Verify no new pods are being scheduled on old agents
Start-Sleep -Seconds 60
Test-NoPodsSchedulingToNodes -ClusterName $ClusterName -NodeNames $oldAgents.Name
```

#### 2.4 Drain and Remove Agents (One at a Time with Monitoring)

```powershell
foreach ($agent in $oldAgents) {
    Write-Output "==== Draining Agent: $($agent.Name) ===="

    # Pre-drain: Check pod distribution
    $podsOnNode = Get-PodsOnNode -ClusterName $ClusterName -NodeName $agent.Name
    Write-Output "Pods to evacuate: $($podsOnNode.Count)"

    # Categorize pods
    $daemonSets = $podsOnNode | Where-Object { $_.OwnerKind -eq "DaemonSet" }
    $statefulSets = $podsOnNode | Where-Object { $_.OwnerKind -eq "StatefulSet" }
    $deployments = $podsOnNode | Where-Object { $_.OwnerKind -eq "Deployment" }
    $standalone = $podsOnNode | Where-Object { $_.OwnerKind -eq $null }

    Write-Output "  - DaemonSets: $($daemonSets.Count)"
    Write-Output "  - StatefulSets: $($statefulSets.Count)"
    Write-Output "  - Deployments: $($deployments.Count)"
    Write-Output "  - Standalone: $($standalone.Count)"

    # Check PodDisruptionBudgets
    $pdbViolations = Test-PodDisruptionBudgets -ClusterName $ClusterName -NodeName $agent.Name
    if ($pdbViolations) {
        Write-Warning "PDB violations detected, will respect during drain"
    }

    # Initiate drain with monitoring
    $drainResult = Start-NodeDrainWithMonitoring `
        -ClusterName $ClusterName `
        -NodeName $agent.Name `
        -TimeoutMinutes 30 `
        -GracePeriodSeconds 300 `
        -IgnoreDaemonSets $true `
        -DeleteEmptyDirData $true `
        -MonitoringIntervalSeconds 30

    if (-not $drainResult.Success) {
        Write-Error "Drain failed for $($agent.Name): $($drainResult.Error)"

        # Diagnostic logging
        Write-Output "Remaining pods:"
        Get-PodsOnNode -ClusterName $ClusterName -NodeName $agent.Name | Format-Table

        # Decision: Skip or abort
        $decision = Read-Host "Continue anyway? (yes/no/abort)"
        if ($decision -eq "abort") {
            throw "Drain failed, aborting cluster cycle"
        } elseif ($decision -ne "yes") {
            continue  # Skip this node
        }
    }

    # Validate pods rescheduled successfully
    Start-Sleep -Seconds 30
    $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName
    if ($unhealthyPods.Count -gt 0) {
        Write-Warning "Unhealthy pods detected after drain:"
        $unhealthyPods | Format-Table
    }

    # Remove node
    Remove-NodeFromPxRke2Cluster `
        -MachineName $agent.Name `
        -ClusterName $ClusterName `
        -SkipDrain $true  # Already drained

    # Post-removal validation
    Test-ClusterHealth -ClusterName $ClusterName

    # Delay before next agent
    Start-Sleep -Seconds 180  # 3 minutes
}
```

**Key Improvements:**

- Pod categorization and PDB awareness
- Extended drain timeout (30 minutes)
- Real-time monitoring during drain
- Decision points for stuck drains
- Post-drain health validation

---

### Phase 3: Post-Cycle Validation

**Purpose:** Confirm cluster health and capacity after cycling

**Steps:**

#### 3.1 Cluster Health Check

```powershell
$healthReport = @{
    ClusterInfo = kubectl cluster-info
    NodeStatus = Get-ClusterInfo -ClusterName $ClusterName
    ComponentStatus = kubectl get componentstatuses
    UnhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName
    PVCStatus = kubectl get pvc --all-namespaces | Where-Object { $_.Status -ne "Bound" }
}

# Validate all critical checks
if ($healthReport.UnhealthyPods.Count -gt 0) {
    Write-Warning "Unhealthy pods detected"
}

if ($healthReport.NodeStatus | Where-Object { $_.Status -ne "Ready" }) {
    Write-Error "Not all nodes are ready"
}
```

#### 3.2 Capacity Verification

```powershell
# Check cluster capacity
$capacity = Get-ClusterCapacity -ClusterName $ClusterName

$capacityReport = @{
    TotalCPU = $capacity.TotalCPU
    AllocatableCPU = $capacity.AllocatableCPU
    TotalMemory = $capacity.TotalMemory
    AllocatableMemory = $capacity.AllocatableMemory
    CPUUtilization = $capacity.CPUUtilization
    MemoryUtilization = $capacity.MemoryUtilization
}

# Warn if utilization is high
if ($capacityReport.CPUUtilization -gt 0.8) {
    Write-Warning "CPU utilization is high: $($capacityReport.CPUUtilization * 100)%"
}

if ($capacityReport.MemoryUtilization -gt 0.8) {
    Write-Warning "Memory utilization is high: $($capacityReport.MemoryUtilization * 100)%"
}
```

#### 3.3 Application Availability Test

```powershell
# Test application endpoints
$endpoints = Get-CriticalEndpoints -ClusterName $ClusterName

foreach ($endpoint in $endpoints) {
    $response = Test-HttpEndpoint -Url $endpoint.Url -ExpectedStatusCode 200 -TimeoutSeconds 10

    if (-not $response.Success) {
        Write-Error "Endpoint check failed: $($endpoint.Name) - $($response.Error)"
    }
}
```

---

## Problem Solutions

### Problem 1: Rolling Deployment Support

**Root Cause:** Deployments lacking proper replicas, PodDisruptionBudgets, and readiness probes

**Solution:**

1. **Audit Workloads:**

   ```powershell
   # Create audit script
   function Get-NonHAWorkloads {
       param($ClusterName)

       $deployments = Invoke-K8CommandJson -ClusterName $ClusterName `
           -Command "get deployments --all-namespaces -o json"

       $nonHA = $deployments.items | Where-Object {
           $_.spec.replicas -lt 2 -or
           $_.spec.strategy.type -ne "RollingUpdate" -or
           $null -eq $_.spec.template.spec.containers[0].readinessProbe
       }

       return $nonHA
   }
   ```

2. **Remediation Template:**

   ```yaml
   # Example: Add to deployments
   spec:
     replicas: 3 # Minimum 2 for HA
     strategy:
       type: RollingUpdate
       rollingUpdate:
         maxUnavailable: 1
         maxSurge: 1
     template:
       spec:
         containers:
           - name: app
             readinessProbe:
               httpGet:
                 path: /health
                 port: 8080
               initialDelaySeconds: 10
               periodSeconds: 5
   ---
   apiVersion: policy/v1
   kind: PodDisruptionBudget
   metadata:
     name: app-pdb
   spec:
     minAvailable: 1
     selector:
       matchLabels:
         app: myapp
   ```

3. **Pre-Cycle Validation:**
   - Automation fails if critical workloads lack HA configuration
   - Generate report of non-compliant workloads
   - Require manual override to proceed

---

### Problem 2: Coupled Cordon/Drain and Deprovisioning

**Root Cause:** `Remove-NodeFromPxRke2Cluster` performs drain immediately before VM deletion

**Solution:**

**Refactor Function:**

```powershell
# New parameter: -SkipDrain
function Remove-NodeFromPxRke2Cluster {
    param(
        [string]$MachineName,
        [string]$ClusterName,
        [switch]$SkipDrain,
        [switch]$MonitorDrain,
        [int]$DrainTimeoutMinutes = 15
    )

    if (-not $SkipDrain) {
        # Existing drain logic
        Invoke-K8Command -ClusterName $ClusterName -Command "cordon $MachineName"

        if ($MonitorDrain) {
            Start-NodeDrainWithMonitoring `
                -ClusterName $ClusterName `
                -NodeName $MachineName `
                -TimeoutMinutes $DrainTimeoutMinutes
        } else {
            Invoke-K8Command -ClusterName $ClusterName `
                -Command "drain $MachineName --ignore-daemonsets --delete-emptydir-data --timeout=$($DrainTimeoutMinutes)m"
        }
    }

    # Delete from Kubernetes
    Invoke-K8Command -ClusterName $ClusterName -Command "delete node $MachineName"

    # Deprovision VM
    Remove-PxVm -MachineName $MachineName

    # Cleanup DNS
    Remove-UnifiDnsRecord -Name $MachineName
}
```

**Usage in Automation:**

```powershell
# Step 1: Cordon all old agents
foreach ($agent in $oldAgents) {
    Invoke-K8Command -ClusterName $ClusterName -Command "cordon $($agent.Name)"
}

# Step 2: Wait and monitor
Start-Sleep -Seconds 300

# Step 3: Drain with monitoring (one at a time)
foreach ($agent in $oldAgents) {
    Start-NodeDrainWithMonitoring -ClusterName $ClusterName -NodeName $agent.Name
    Wait-PodsRescheduled -ClusterName $ClusterName -TimeoutMinutes 10
}

# Step 4: Deprovision (skipping drain since already done)
foreach ($agent in $oldAgents) {
    Remove-NodeFromPxRke2Cluster -MachineName $agent.Name -ClusterName $ClusterName -SkipDrain
}
```

---

### Problem 3: Insufficient Drain Monitoring

**Root Cause:** No visibility into pod eviction progress or stuck pods

**Solution:**

**New Function:**

```powershell
function Start-NodeDrainWithMonitoring {
    param(
        [string]$ClusterName,
        [string]$NodeName,
        [int]$TimeoutMinutes = 30,
        [int]$MonitoringIntervalSeconds = 30,
        [int]$GracePeriodSeconds = 300,
        [switch]$IgnoreDaemonSets = $true,
        [switch]$DeleteEmptyDirData = $true
    )

    $startTime = Get-Date
    $timeoutTime = $startTime.AddMinutes($TimeoutMinutes)

    # Get initial pod count
    $initialPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName |
        Where-Object { $_.OwnerKind -ne "DaemonSet" }
    $initialCount = $initialPods.Count

    Write-Output "Starting drain of $NodeName ($initialCount pods to evacuate)"

    # Start drain in background
    $drainJob = Start-Job -ScriptBlock {
        param($ClusterName, $NodeName, $GracePeriod, $IgnoreDS, $DeleteEmpty, $Timeout)

        $kubeconfig = "$env:RKE2_PROVISION_CLUSTER_STORAGE\$ClusterName\remote.yaml"

        $cmd = "kubectl --kubeconfig=`"$kubeconfig`" drain $NodeName " +
               "--grace-period=$GracePeriod " +
               "--timeout=$($Timeout)m " +
               "--delete-emptydir-data=$DeleteEmpty " +
               "--ignore-daemonsets=$IgnoreDS " +
               "--force=true"

        Invoke-Expression $cmd
    } -ArgumentList $ClusterName, $NodeName, $GracePeriodSeconds, $IgnoreDaemonSets, $DeleteEmptyDirData, $TimeoutMinutes

    # Monitor progress
    while ((Get-Date) -lt $timeoutTime) {
        Start-Sleep -Seconds $MonitoringIntervalSeconds

        # Check if drain job completed
        $jobState = $drainJob.State
        if ($jobState -eq "Completed") {
            $drainJob | Receive-Job
            Write-Output "Drain completed successfully"
            return @{ Success = $true }
        } elseif ($jobState -eq "Failed") {
            $error = $drainJob | Receive-Job
            Write-Error "Drain job failed: $error"
            return @{ Success = $false; Error = $error }
        }

        # Get current pod count
        $currentPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName |
            Where-Object { $_.OwnerKind -ne "DaemonSet" }
        $currentCount = $currentPods.Count
        $evacuated = $initialCount - $currentCount
        $progress = if ($initialCount -gt 0) { [Math]::Round(($evacuated / $initialCount) * 100, 1) } else { 100 }

        Write-Output "Drain progress: $evacuated/$initialCount pods evacuated ($progress%)"

        # List remaining pods
        if ($currentPods.Count -gt 0 -and $currentPods.Count -le 10) {
            Write-Output "Remaining pods:"
            foreach ($pod in $currentPods) {
                $phase = $pod.Phase
                $reason = $pod.Reason
                Write-Output "  - $($pod.Namespace)/$($pod.Name) [$phase] $reason"
            }
        }

        # Check for stuck pods
        $stuckPods = $currentPods | Where-Object {
            $_.Phase -eq "Terminating" -and
            ((Get-Date) - [DateTime]$_.DeletionTimestamp).TotalMinutes -gt 10
        }

        if ($stuckPods.Count -gt 0) {
            Write-Warning "Stuck pods detected (Terminating > 10 minutes):"
            $stuckPods | ForEach-Object {
                Write-Warning "  - $($_.Namespace)/$($_.Name)"

                # Attempt to force delete
                Write-Output "Attempting force delete..."
                Invoke-K8Command -ClusterName $ClusterName `
                    -Command "delete pod $($_.Name) -n $($_.Namespace) --force --grace-period=0"
            }
        }

        # Check PodDisruptionBudgets blocking eviction
        $pdbBlockers = Get-PDBBlockers -ClusterName $ClusterName -NodeName $NodeName
        if ($pdbBlockers.Count -gt 0) {
            Write-Warning "PodDisruptionBudgets blocking eviction:"
            $pdbBlockers | ForEach-Object {
                Write-Warning "  - $($_.PDBName): $($_.BlockedPods.Count) pods blocked"
            }
        }
    }

    # Timeout reached
    Write-Error "Drain timeout reached after $TimeoutMinutes minutes"
    $drainJob | Stop-Job

    $remainingPods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName
    Write-Output "Remaining pods on node:"
    $remainingPods | Format-Table Namespace, Name, Phase, Reason

    return @{
        Success = $false
        Error = "Timeout after $TimeoutMinutes minutes"
        RemainingPods = $remainingPods
    }
}
```

**Helper Functions:**

```powershell
function Get-PodsOnNode {
    param($ClusterName, $NodeName)

    $pods = Invoke-K8CommandJson -ClusterName $ClusterName `
        -Command "get pods --all-namespaces --field-selector spec.nodeName=$NodeName -o json"

    return $pods.items | Select-Object `
        @{N="Namespace";E={$_.metadata.namespace}},
        @{N="Name";E={$_.metadata.name}},
        @{N="Phase";E={$_.status.phase}},
        @{N="Reason";E={$_.status.reason}},
        @{N="OwnerKind";E={$_.metadata.ownerReferences[0].kind}},
        @{N="DeletionTimestamp";E={$_.metadata.deletionTimestamp}}
}

function Get-PDBBlockers {
    param($ClusterName, $NodeName)

    # Get all PDBs
    $pdbs = Invoke-K8CommandJson -ClusterName $ClusterName `
        -Command "get pdb --all-namespaces -o json"

    # Get pods on node
    $podsOnNode = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName

    $blockers = @()
    foreach ($pdb in $pdbs.items) {
        $currentHealthy = $pdb.status.currentHealthy
        $minAvailable = $pdb.spec.minAvailable
        $disruptionsAllowed = $pdb.status.disruptionsAllowed

        if ($disruptionsAllowed -eq 0) {
            $matchingPods = $podsOnNode | Where-Object {
                # Check if pod matches PDB selector
                # (Simplified - real implementation needs label matching)
                $true
            }

            if ($matchingPods.Count -gt 0) {
                $blockers += @{
                    PDBName = "$($pdb.metadata.namespace)/$($pdb.metadata.name)"
                    DisruptionsAllowed = $disruptionsAllowed
                    CurrentHealthy = $currentHealthy
                    MinAvailable = $minAvailable
                    BlockedPods = $matchingPods
                }
            }
        }
    }

    return $blockers
}
```

---

### Problem 4: Disk I/O Blocking

**Root Cause:** Proxmox VM cloning saturates disk I/O during the copy operation, causing service disruptions on other VMs sharing the same storage

**Solution: Proxmox Clone Bandwidth Limiting**

Proxmox has built-in support for throttling the clone operation using the `bwlimit` parameter, which limits I/O bandwidth in KiB/s.

#### Approach 1: Global Datacenter Configuration (Recommended)

Set a datacenter-wide clone bandwidth limit in `/etc/pve/datacenter.cfg`:

```bash
# Edit on Proxmox host
ssh root@pxhp
nano /etc/pve/datacenter.cfg

# Add or modify the bwlimit line
# Values are in KiB/s (1024 bytes per second)
# Example: 40960 KiB/s = 40 MiB/s
bwlimit: clone=40960,default=40960,migration=40960,move=40960,restore=40960
```

**Recommended Starting Values:**

- **Conservative (Safe):** `clone=20480` (20 MiB/s) - Minimal impact, longer clone times
- **Moderate:** `clone=40960` (40 MiB/s) - Balanced approach
- **Aggressive:** `clone=81920` (80 MiB/s) - Faster clones, may still cause some I/O delay

#### Approach 2: Per-Clone API Parameter

Override the datacenter limit for individual clone operations via the Proxmox API:

```powershell
function New-PxVmCloneThrottled {
    param(
        [string]$Node = "pxhp",
        [string]$SourceVmId,
        [string]$NewVmId,
        [string]$Name,
        [string]$Storage = "vmthin",
        [int]$BandwidthLimitKiBs = 40960  # 40 MiB/s default
    )

    Write-Output "Cloning VM $SourceVmId -> $NewVmId with bandwidth limit: $([Math]::Round($BandwidthLimitKiBs/1024, 1)) MiB/s"

    # Clone with bandwidth limit
    $cloneParams = @{
        newid = $NewVmId
        name = $Name
        full = 1  # Full clone
        storage = $Storage
        bwlimit = $BandwidthLimitKiBs  # Bandwidth limit in KiB/s
    }

    $task = Invoke-PxApi -Method POST -Path "/nodes/$Node/qemu/$SourceVmId/clone" -Body $cloneParams

    # Wait for clone to complete with progress monitoring
    Wait-PxTaskWithProgress -Node $Node -TaskUpid $task -OperationName "Clone VM"

    Write-Output "Clone completed: $NewVmId"
}

function Wait-PxTaskWithProgress {
    param(
        [string]$Node,
        [string]$TaskUpid,
        [string]$OperationName,
        [int]$PollIntervalSeconds = 5
    )

    Write-Output "Monitoring task: $OperationName"

    while ($true) {
        $taskStatus = Invoke-PxApi -Method GET -Path "/nodes/$Node/tasks/$TaskUpid/status"

        if ($taskStatus.status -eq "stopped") {
            if ($taskStatus.exitstatus -eq "OK") {
                Write-Output "Task completed successfully"
                return $true
            } else {
                Write-Error "Task failed: $($taskStatus.exitstatus)"
                throw "Task failed"
            }
        }

        # Show progress if available
        if ($null -ne $taskStatus.progress) {
            $percent = [Math]::Round($taskStatus.progress * 100, 1)
            Write-Output "Progress: $percent%"
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }
}
```

#### Approach 3: Dynamic Bandwidth Limiting Based on Storage Load

Adjust bandwidth limits based on current storage I/O delay:

```powershell
function Get-DynamicCloneBandwidthLimit {
    param(
        [string]$Node = "pxhp",
        [string]$Storage = "vmthin",
        [int]$BaselineLimitKiBs = 40960,    # 40 MiB/s baseline
        [int]$ConservativeLimitKiBs = 20480, # 20 MiB/s when storage is busy
        [double]$IODelayThreshold = 10.0     # % I/O delay threshold
    )

    # Get current I/O delay from storage
    $rrdData = Invoke-PxApi -Method GET -Path "/nodes/$Node/storage/$Storage/rrddata" -Query @{
        timeframe = "hour"
    }

    # Calculate recent average I/O delay
    $recentData = $rrdData | Select-Object -Last 12  # Last hour at 5-min intervals
    $avgIODelay = ($recentData | Measure-Object -Property io_delay -Average).Average

    Write-Output "Current average I/O delay on $Storage: $([Math]::Round($avgIODelay, 2))%"

    if ($avgIODelay -gt $IODelayThreshold) {
        Write-Warning "Storage is busy (I/O delay: $([Math]::Round($avgIODelay, 2))%), using conservative bandwidth limit"
        return $ConservativeLimitKiBs
    } else {
        Write-Output "Storage is healthy, using baseline bandwidth limit"
        return $BaselineLimitKiBs
    }
}

# Usage in provisioning
$bwLimit = Get-DynamicCloneBandwidthLimit -Node "pxhp" -Storage "vmthin"

New-PxVmCloneThrottled `
    -SourceVmId $templateVmId `
    -NewVmId $newVmId `
    -Name $vmName `
    -BandwidthLimitKiBs $bwLimit
```

#### Known Issues and Workarounds

**Issue 1: bwlimit Not Respected (PVE 9 with QEMU >= 10.0)**

- **Symptom:** Clone operations ignore bandwidth limits and run at full speed
- **Root Cause:** Regression in Proxmox VE 9 with machine versions >= 10.0 due to QEMU -blockdev changes
- **Workaround:**
  - Option A: Use machine version 9.2 or lower for template VMs
  - Option B: Check if your Proxmox version has the fix applied (check Proxmox forums for updates)

```powershell
# Check current machine version of template
function Get-PxVmMachineVersion {
    param(
        [string]$Node = "pxhp",
        [string]$VmId
    )

    $config = Invoke-PxApi -Method GET -Path "/nodes/$Node/qemu/$VmId/config"
    return $config.machine
}

# Set machine version to 9.2 if needed
function Set-PxVmMachineVersion {
    param(
        [string]$Node = "pxhp",
        [string]$VmId,
        [string]$MachineVersion = "pc-i440fx-9.2"  # or "pc-q35-9.2"
    )

    Invoke-PxApi -Method PUT -Path "/nodes/$Node/qemu/$VmId/config" -Body @{
        machine = $MachineVersion
    }

    Write-Output "Set VM $VmId machine version to $MachineVersion"
}
```

#### Testing and Validation

**Step 1: Establish Baseline**

```powershell
# Measure I/O delay before implementing throttling
function Measure-StorageIODelay {
    param(
        [string]$Node = "pxhp",
        [string]$Storage = "vmthin",
        [int]$DurationMinutes = 60
    )

    $rrdData = Invoke-PxApi -Method GET -Path "/nodes/$Node/storage/$Storage/rrddata" -Query @{
        timeframe = "hour"
    }

    $stats = $rrdData | Measure-Object -Property io_delay -Average -Maximum -Minimum

    Write-Output "Storage I/O Delay Statistics (last 60 minutes):"
    Write-Output "  Average: $([Math]::Round($stats.Average, 2))%"
    Write-Output "  Maximum: $([Math]::Round($stats.Maximum, 2))%"
    Write-Output "  Minimum: $([Math]::Round($stats.Minimum, 2))%"

    return $stats
}

# Test before change
$baselineStats = Measure-StorageIODelay
```

**Step 2: Test Clone with Different Limits**

```powershell
# Test different bandwidth limits and measure impact
$testLimits = @(81920, 40960, 20480, 10240)  # 80, 40, 20, 10 MiB/s

foreach ($limit in $testLimits) {
    Write-Output "`n=== Testing bwlimit: $limit KiB/s ($([Math]::Round($limit/1024, 1)) MiB/s) ==="

    # Start monitoring I/O delay in background
    $monitorJob = Start-Job -ScriptBlock {
        param($Node, $Storage)
        # Monitor for spikes during clone
        # Implementation details...
    } -ArgumentList "pxhp", "vmthin"

    # Perform clone
    $startTime = Get-Date
    New-PxVmCloneThrottled -SourceVmId 999 -NewVmId 200 -Name "test-clone" -BandwidthLimitKiBs $limit
    $duration = ((Get-Date) - $startTime).TotalMinutes

    # Stop monitoring
    $monitorJob | Stop-Job | Remove-Job

    Write-Output "Clone duration: $([Math]::Round($duration, 1)) minutes"

    # Clean up test VM
    Remove-PxVm -Node "pxhp" -VmId 200
}
```

**Step 3: Monitor Production Impact**

```powershell
# Monitor during actual cycling
function Monitor-CloneImpact {
    param(
        [string]$Node = "pxhp",
        [string]$Storage = "vmthin",
        [int]$SampleIntervalSeconds = 30
    )

    $samples = @()

    while ($true) {
        $rrdData = Invoke-PxApi -Method GET -Path "/nodes/$Node/storage/$Storage/rrddata" -Query @{
            timeframe = "hour"
        }

        $latest = $rrdData | Select-Object -Last 1
        $sample = @{
            Timestamp = Get-Date
            IODelay = $latest.io_delay
            Read = $latest.read
            Write = $latest.write
        }

        $samples += $sample

        Write-Output "[$(Get-Date -Format 'HH:mm:ss')] I/O Delay: $([Math]::Round($sample.IODelay, 2))% | Read: $([Math]::Round($sample.Read / 1MB, 2)) MB/s | Write: $([Math]::Round($sample.Write / 1MB, 2)) MB/s"

        if ($sample.IODelay -gt 50) {
            Write-Warning "HIGH I/O DELAY DETECTED!"
        }

        Start-Sleep -Seconds $SampleIntervalSeconds
    }
}
```

#### Implementation Plan

1. **Set Datacenter bwlimit** on Proxmox host to conservative value (20-40 MiB/s) as a safety net
2. **Always specify bwlimit in API calls** - Don't rely solely on datacenter defaults for defense in depth
3. **Test with single clone** and monitor I/O delay on production VMs
4. **Adjust limit** based on test results (increase if no impact, decrease if still seeing delays)
5. **Implement dynamic limiting** function for production use
6. **Monitor clone duration** vs I/O impact tradeoff

**Best Practice**: Configure both global datacenter setting AND per-operation parameter:

- Global setting acts as a safety net if scripts fail to specify limit
- Per-operation setting provides explicit control and visibility
- Scripts should never rely on implicit/global settings for critical parameters

#### Additional I/O Mitigation Strategies

**Storage-Level Optimizations:**

- Check LVM-thin pool fragmentation: `lvs -a -o+seg_monitor`
- Verify I/O scheduler is appropriate: `cat /sys/block/*/queue/scheduler`
  - For SSDs: `none` or `mq-deadline`
  - For HDDs: `deadline` or `bfq`
- Monitor drive temperatures (thermal throttling can cause I/O delays)

**Long-Term: Dedicated Clone Storage**

- Create separate LVM-thin pool for cloning operations
- Clone to dedicated storage, then migrate to production storage
- Isolates I/O impact from production workloads

---

### Problem 5: Storage Balancing on pxhp

**Root Cause:** Manual storage selection doesn't account for current distribution

**Solution:**

```powershell
function Get-BalancedStoragePool {
    param(
        [string]$ProxmoxNode,
        [string[]]$StoragePools = @("vmthin", "vmthin2", "vmthin3")
    )

    # Get current VM distribution across storage pools
    $vms = Invoke-PxApi -Method GET -Path "/nodes/$ProxmoxNode/qemu"

    $distribution = @{}
    foreach ($pool in $StoragePools) {
        $distribution[$pool] = 0
    }

    foreach ($vm in $vms) {
        $config = Invoke-PxApi -Method GET -Path "/nodes/$ProxmoxNode/qemu/$($vm.vmid)/config"

        # Parse storage from scsi0 config
        if ($config.scsi0 -match "^([^:]+):") {
            $storage = $Matches[1]
            if ($distribution.ContainsKey($storage)) {
                $distribution[$storage]++
            }
        }
    }

    # Get storage capacity
    $storageInfo = @{}
    foreach ($pool in $StoragePools) {
        $info = Invoke-PxApi -Method GET -Path "/storage/$pool"
        $storageInfo[$pool] = @{
            Total = $info.total
            Used = $info.used
            Available = $info.avail
            UsedPercent = ($info.used / $info.total) * 100
            VMCount = $distribution[$pool]
        }
    }

    # Calculate score (lower is better)
    $scores = @{}
    foreach ($pool in $StoragePools) {
        $info = $storageInfo[$pool]

        # Score based on:
        # - Used percentage (weight: 0.6)
        # - VM count relative to others (weight: 0.4)
        $avgVMCount = ($distribution.Values | Measure-Object -Average).Average
        $vmCountScore = if ($avgVMCount -gt 0) { $info.VMCount / $avgVMCount } else { 0 }

        $scores[$pool] = ($info.UsedPercent * 0.6) + ($vmCountScore * 100 * 0.4)
    }

    # Select pool with lowest score
    $selected = $scores.GetEnumerator() | Sort-Object Value | Select-Object -First 1

    Write-Output "Storage distribution:"
    foreach ($pool in $StoragePools) {
        $info = $storageInfo[$pool]
        Write-Output "  $pool: $($info.VMCount) VMs, $([Math]::Round($info.UsedPercent, 1))% used, Score: $([Math]::Round($scores[$pool], 2))"
    }

    Write-Output "Selected: $($selected.Name)"

    return $selected.Name
}
```

**Integration:**

```powershell
# Use in provisioning
$balancedStorage = Get-BalancedStoragePool -ProxmoxNode "pxhp"

Add-PxNodeToRke2Cluster `
    -ClusterName $ClusterName `
    -DnsDomain $DnsDomain `
    -VmSize "large" `
    -NodeType "agent" `
    -ClusterNodeStorage $balancedStorage
```

---

### Problem 6: Unifi API Resilience

**Root Cause:** Network or API transient failures cause provisioning to fail

**Solution:**

**Retry Logic Wrapper:**

```powershell
function Invoke-UnifiApiWithRetry {
    param(
        [scriptblock]$ScriptBlock,
        [int]$MaxRetries = 3,
        [int]$RetryDelaySeconds = 10,
        [string]$OperationName = "Unifi API call"
    )

    $attempt = 0
    $lastError = $null

    while ($attempt -lt $MaxRetries) {
        $attempt++

        try {
            Write-Verbose "$OperationName (attempt $attempt/$MaxRetries)"
            $result = & $ScriptBlock
            return $result
        } catch {
            $lastError = $_
            Write-Warning "$OperationName failed (attempt $attempt/$MaxRetries): $($_.Exception.Message)"

            if ($attempt -lt $MaxRetries) {
                Write-Output "Retrying in $RetryDelaySeconds seconds..."
                Start-Sleep -Seconds $RetryDelaySeconds
            }
        }
    }

    throw "Operation failed after $MaxRetries attempts: $lastError"
}
```

**Refactor Unifi Functions:**

```powershell
# Update Unifi.psm1 functions to use retry logic
function New-UnifiDhcpReservation {
    param(
        [string]$MacAddress,
        [string]$IpAddress,
        [string]$Name
    )

    Invoke-UnifiApiWithRetry -OperationName "Create DHCP reservation for $Name" -ScriptBlock {
        # Existing logic
        $body = @{
            mac = $MacAddress
            fixed_ip = $IpAddress
            name = $Name
        } | ConvertTo-Json

        Invoke-RestMethod -Uri "$env:UNIFI_API_URL/dhcp/reservations" `
            -Method POST `
            -Headers $headers `
            -Body $body
    }
}

function New-UnifiDnsRecord {
    param(
        [string]$Name,
        [string]$IpAddress,
        [string]$Domain
    )

    Invoke-UnifiApiWithRetry -OperationName "Create DNS record for $Name.$Domain" -ScriptBlock {
        # Existing logic
        $body = @{
            host = $Name
            domain = $Domain
            ip = $IpAddress
        } | ConvertTo-Json

        Invoke-RestMethod -Uri "$env:UNIFI_API_URL/dns/records" `
            -Method POST `
            -Headers $headers `
            -Body $body
    }
}
```

**Health Check Before Provisioning:**

```powershell
function Test-UnifiApiAvailable {
    param([int]$TimeoutSeconds = 10)

    try {
        $response = Invoke-RestMethod -Uri "$env:UNIFI_API_URL/health" `
            -TimeoutSec $TimeoutSeconds `
            -ErrorAction Stop

        return $response.status -eq "healthy"
    } catch {
        Write-Warning "Unifi API health check failed: $($_.Exception.Message)"
        return $false
    }
}

# Use in pre-flight validation
if (-not (Test-UnifiApiAvailable)) {
    throw "Unifi API is not available, cannot proceed with provisioning"
}
```

---

### Problem 7: DNS Propagation Delays

**Root Cause:** m5proxy (DNS resolver) cache doesn't update immediately

**Solution:**

**Force DNS Refresh on m5proxy:**

```powershell
function Invoke-DnsRefresh {
    param(
        [string]$DnsServerHost = "192.168.1.18",
        [string]$SshUser = "admin"
    )

    Write-Output "Forcing DNS refresh on $DnsServerHost..."

    # Restart systemd-resolved (or dnsmasq, depending on setup)
    $commands = @(
        "sudo systemctl restart systemd-resolved",
        "sudo systemctl restart nginx",  # If nginx is handling DNS
        "sleep 5"
    )

    foreach ($cmd in $commands) {
        try {
            ssh $SshUser@$DnsServerHost $cmd
            Write-Output "  Executed: $cmd"
        } catch {
            Write-Warning "  Failed to execute: $cmd"
        }
    }

    Write-Output "DNS refresh complete"
}
```

**Wait for DNS Propagation:**

```powershell
function Wait-DnsRecord {
    param(
        [string]$Hostname,
        [string]$ExpectedIp,
        [int]$TimeoutSeconds = 120,
        [string]$DnsServer = "192.168.1.18"
    )

    $startTime = Get-Date
    $timeoutTime = $startTime.AddSeconds($TimeoutSeconds)

    Write-Output "Waiting for DNS record: $Hostname -> $ExpectedIp"

    while ((Get-Date) -lt $timeoutTime) {
        try {
            $resolved = Resolve-DnsName -Name $Hostname -Server $DnsServer -ErrorAction Stop

            if ($resolved.IPAddress -contains $ExpectedIp) {
                Write-Output "DNS record resolved successfully"
                return $true
            }

            Write-Verbose "DNS returned: $($resolved.IPAddress -join ', '), expected: $ExpectedIp"
        } catch {
            Write-Verbose "DNS resolution failed: $($_.Exception.Message)"
        }

        Start-Sleep -Seconds 5
    }

    Write-Warning "DNS record did not propagate within $TimeoutSeconds seconds"

    # Force DNS refresh and try one more time
    Invoke-DnsRefresh -DnsServerHost $DnsServer
    Start-Sleep -Seconds 10

    try {
        $resolved = Resolve-DnsName -Name $Hostname -Server $DnsServer -ErrorAction Stop
        if ($resolved.IPAddress -contains $ExpectedIp) {
            Write-Output "DNS record resolved after forced refresh"
            return $true
        }
    } catch {
        # Still failed
    }

    return $false
}
```

**Integration:**

```powershell
# In Add-PxNodeToRke2Cluster, after creating DNS record
New-UnifiDnsRecord -Name $nodeName -IpAddress $ipAddress -Domain $dnsDomain

# Wait for DNS to propagate
$dnsReady = Wait-DnsRecord -Hostname "$nodeName.$dnsDomain" -ExpectedIp $ipAddress

if (-not $dnsReady) {
    Write-Error "DNS record for $nodeName.$dnsDomain did not propagate"
    # Cleanup and abort
    throw "DNS propagation failed"
}
```

---

### Problem 8: Production Service Dependencies

**Root Cause:** Cycling depends on unifi-ipmanager and identity-server running in production cluster

**Solution:**

#### Short-Term: Pre-Flight Dependency Check

```powershell
function Test-ProductionServicesAvailable {
    param(
        [string]$UnifiApiUrl = $env:UNIFI_API_URL,
        [string]$IdentityServerUrl = $env:IDENTITY_SERVER_URL
    )

    $results = @{}

    # Test Unifi API Manager
    try {
        $response = Invoke-RestMethod -Uri "$UnifiApiUrl/health" -TimeoutSec 10
        $results["UnifiApiManager"] = @{
            Available = $true
            ResponseTime = $response.responseTime
        }
    } catch {
        $results["UnifiApiManager"] = @{
            Available = $false
            Error = $_.Exception.Message
        }
    }

    # Test Identity Server
    try {
        $response = Invoke-RestMethod -Uri "$IdentityServerUrl/.well-known/openid-configuration" -TimeoutSec 10
        $results["IdentityServer"] = @{
            Available = $true
            Issuer = $response.issuer
        }
    } catch {
        $results["IdentityServer"] = @{
            Available = $false
            Error = $_.Exception.Message
        }
    }

    # Check if all required services are available
    $allAvailable = ($results.Values | Where-Object { -not $_.Available }).Count -eq 0

    if (-not $allAvailable) {
        Write-Warning "Production service dependencies not fully available:"
        $results.GetEnumerator() | ForEach-Object {
            $status = if ($_.Value.Available) { "OK" } else { "FAILED: $($_.Value.Error)" }
            Write-Warning "  $($_.Key): $status"
        }
    }

    return @{
        AllAvailable = $allAvailable
        Services = $results
    }
}

# Use in pre-flight check
$depCheck = Test-ProductionServicesAvailable
if (-not $depCheck.AllAvailable) {
    throw "Cannot proceed with cycling: Production service dependencies unavailable"
}
```

#### Medium-Term: High-Availability Deployment

- Deploy unifi-ipmanager and identity-server to multiple clusters
- Use load balancer or DNS-based failover
- Ensure at least one instance is always available

#### Long-Term: Decouple Dependencies

- Move unifi-ipmanager to standalone VM (not in any cycling cluster)
- Consider using Proxmox's built-in DHCP/DNS instead of Unifi
- Implement local identity caching or use external IdP (Azure AD, Okta)

---

## Diagnostic Framework

### Real-Time Monitoring Dashboard

**Metrics to Track:**

1. Node provisioning progress (current phase, nodes added/removed)
2. Drain progress (pods evacuated, stuck pods)
3. Cluster health (node status, pod health, PDB violations)
4. I/O metrics on Proxmox storage
5. API call success/failure rates (Unifi, Proxmox)

**Implementation:**

- Export metrics to Grafana via Grafana Agent
- Create dashboard for cycling operations
- Alert on anomalies (drain timeout, API failures, high I/O)

### Diagnostic Commands

**Quick Health Check:**

```powershell
function Get-ClusterCyclingStatus {
    param([string]$ClusterName)

    Write-Output "=== Cluster Cycling Status: $ClusterName ==="

    # Node status
    $nodes = Get-ClusterInfo -ClusterName $ClusterName
    Write-Output "`nNodes:"
    $nodes | Format-Table Name, Status, Age, Roles

    # Pods health
    $unhealthyPods = Get-UnhealthyPods -ClusterName $ClusterName
    Write-Output "`nUnhealthy Pods: $($unhealthyPods.Count)"
    if ($unhealthyPods.Count -gt 0 -and $unhealthyPods.Count -le 20) {
        $unhealthyPods | Format-Table Namespace, Name, Phase, Reason
    }

    # PDB status
    $pdbs = Invoke-K8CommandJson -ClusterName $ClusterName -Command "get pdb --all-namespaces -o json"
    $blockedPdbs = $pdbs.items | Where-Object { $_.status.disruptionsAllowed -eq 0 }
    Write-Output "`nPodDisruptionBudgets with 0 disruptions allowed: $($blockedPdbs.Count)"

    # Cluster capacity
    $capacity = Get-ClusterCapacity -ClusterName $ClusterName
    Write-Output "`nCluster Capacity:"
    Write-Output "  CPU: $($capacity.AllocatableCPU) / $($capacity.TotalCPU) ($([Math]::Round($capacity.CPUUtilization * 100, 1))% utilized)"
    Write-Output "  Memory: $([Math]::Round($capacity.AllocatableMemory / 1GB, 1))GB / $([Math]::Round($capacity.TotalMemory / 1GB, 1))GB ($([Math]::Round($capacity.MemoryUtilization * 100, 1))% utilized)"

    # Recent events
    $events = Invoke-K8CommandJson -ClusterName $ClusterName `
        -Command "get events --all-namespaces --sort-by=.lastTimestamp -o json" |
        Select-Object -Last 10

    Write-Output "`nRecent Cluster Events:"
    $events.items | ForEach-Object {
        Write-Output "  [$($_.type)] $($_.involvedObject.kind)/$($_.involvedObject.name): $($_.message)"
    }
}
```

**Stuck Drain Diagnostics:**

```powershell
function Get-DrainBlockersDiagnostics {
    param(
        [string]$ClusterName,
        [string]$NodeName
    )

    Write-Output "=== Drain Blockers Diagnostics: $NodeName ==="

    # Pods still on node
    $pods = Get-PodsOnNode -ClusterName $ClusterName -NodeName $NodeName
    Write-Output "`nPods remaining on node: $($pods.Count)"

    # Categorize by reason
    $reasons = $pods | Group-Object Phase
    foreach ($reason in $reasons) {
        Write-Output "  $($reason.Name): $($reason.Count) pods"
    }

    # Check for pods in Terminating state
    $terminatingPods = $pods | Where-Object { $_.Phase -eq "Terminating" }
    if ($terminatingPods.Count -gt 0) {
        Write-Output "`nTerminating Pods:"
        foreach ($pod in $terminatingPods) {
            $podDetail = Invoke-K8CommandJson -ClusterName $ClusterName `
                -Command "get pod $($pod.Name) -n $($pod.Namespace) -o json"

            Write-Output "  - $($pod.Namespace)/$($pod.Name)"
            Write-Output "    Deletion Timestamp: $($podDetail.metadata.deletionTimestamp)"
            Write-Output "    Deletion Grace Period: $($podDetail.metadata.deletionGracePeriodSeconds)s"
            Write-Output "    Finalizers: $($podDetail.metadata.finalizers -join ', ')"

            # Check for stuck finalizers
            if ($podDetail.metadata.finalizers.Count -gt 0) {
                Write-Warning "    Pod has finalizers that may be preventing deletion"
            }
        }
    }

    # Check PodDisruptionBudgets
    $pdbBlockers = Get-PDBBlockers -ClusterName $ClusterName -NodeName $NodeName
    if ($pdbBlockers.Count -gt 0) {
        Write-Output "`nPodDisruptionBudgets blocking eviction:"
        foreach ($blocker in $pdbBlockers) {
            Write-Output "  - $($blocker.PDBName)"
            Write-Output "    Disruptions Allowed: $($blocker.DisruptionsAllowed)"
            Write-Output "    Current Healthy: $($blocker.CurrentHealthy)"
            Write-Output "    Min Available: $($blocker.MinAvailable)"
        }
    }

    # Check for local storage
    $podsWithLocalStorage = $pods | Where-Object {
        $podDetail = Invoke-K8CommandJson -ClusterName $ClusterName `
            -Command "get pod $($_.Name) -n $($_.Namespace) -o json"

        $hasEmptyDir = $podDetail.spec.volumes | Where-Object { $_.emptyDir -ne $null }
        $hasHostPath = $podDetail.spec.volumes | Where-Object { $_.hostPath -ne $null }

        return ($hasEmptyDir -or $hasHostPath)
    }

    if ($podsWithLocalStorage.Count -gt 0) {
        Write-Output "`nPods with local storage (may require --delete-emptydir-data):"
        $podsWithLocalStorage | ForEach-Object {
            Write-Output "  - $($_.Namespace)/$($_.Name)"
        }
    }

    # Suggest remediation
    Write-Output "`n=== Suggested Remediation ==="

    if ($terminatingPods.Count -gt 0) {
        Write-Output "1. Force delete stuck terminating pods:"
        foreach ($pod in $terminatingPods) {
            Write-Output "   kubectl delete pod $($pod.Name) -n $($pod.Namespace) --force --grace-period=0"
        }
    }

    if ($pdbBlockers.Count -gt 0) {
        Write-Output "2. Temporarily adjust PodDisruptionBudgets:"
        foreach ($blocker in $pdbBlockers) {
            Write-Output "   kubectl patch pdb $($blocker.PDBName) -p '{\"spec\":{\"minAvailable\":0}}'"
        }
    }

    if ($podsWithLocalStorage.Count -gt 0) {
        Write-Output "3. Ensure drain command includes --delete-emptydir-data flag"
    }
}
```

**I/O Impact Assessment:**

```powershell
function Get-ProxmoxStorageIOMetrics {
    param(
        [string]$ProxmoxNode = "pxhp",
        [string]$StoragePool = "vmthin"
    )

    # Query Proxmox API for storage metrics
    $rrdData = Invoke-PxApi -Method GET -Path "/nodes/$ProxmoxNode/storage/$StoragePool/rrddata" -Query @{
        timeframe = "hour"
    }

    # Calculate average I/O delay
    $avgIODelay = ($rrdData | Measure-Object -Property io_delay -Average).Average
    $maxIODelay = ($rrdData | Measure-Object -Property io_delay -Maximum).Maximum

    Write-Output "Storage I/O Metrics: $StoragePool on $ProxmoxNode"
    Write-Output "  Average I/O Delay (1h): $([Math]::Round($avgIODelay, 2))%"
    Write-Output "  Maximum I/O Delay (1h): $([Math]::Round($maxIODelay, 2))%"

    if ($maxIODelay -gt 50) {
        Write-Warning "High I/O delay detected! This may impact cluster stability."
    }

    return @{
        AvgIODelay = $avgIODelay
        MaxIODelay = $maxIODelay
        Healthy = $maxIODelay -lt 50
    }
}
```

---

## Implementation Roadmap

### Phase 1: Foundation (Weeks 1-2)

**Objective:** Create core automation functions and fix immediate issues

**Tasks:**

1. Refactor `Remove-NodeFromPxRke2Cluster` to support `-SkipDrain`
2. Implement `Start-NodeDrainWithMonitoring` function
3. Add retry logic to Unifi.psm1
4. Implement DNS propagation wait logic
5. Create `Test-ClusterReadyForCycling` pre-flight check
6. Implement storage balancing function
7. Create diagnostic functions

**Deliverables:**

- Updated PowerShell modules
- Unit tests for new functions
- Documentation for manual testing

---

### Phase 2: Pipeline Development (Weeks 3-4)

**Objective:** Build Azure DevOps pipeline for automated cycling

**Tasks:**

1. Create `template-clustercycle-v2.yaml` template
2. Create `pipeline-cycle-cluster.yaml` for each cluster
3. Implement Phase 0 (Pre-Flight) in pipeline
4. Implement Phase 1 (Server Cycling) in pipeline
5. Implement Phase 2 (Agent Cycling) in pipeline
6. Implement Phase 3 (Post-Cycle Validation) in pipeline
7. Add manual approval gates
8. Configure scheduled triggers (evening hours)

**Deliverables:**

- Azure DevOps pipeline YAML files
- Pipeline documentation
- Dry-run testing in dev cluster

---

### Phase 3: I/O Optimization (Weeks 5-6)

**Objective:** Research and implement I/O throttling

**Tasks:**

1. Research Proxmox I/O limiting options (iops_rd, iops_wr, bwlimit)
2. Benchmark current I/O during provisioning
3. Test I/O limits with various thresholds
4. Implement dynamic I/O throttling in provisioning functions
5. Monitor production impact during test cycling
6. Document optimal I/O limits

**Deliverables:**

- I/O limiting implementation
- Benchmarking report
- Production monitoring dashboard

---

### Phase 4: Observability (Weeks 7-8)

**Objective:** Build monitoring and alerting for cycling operations

**Tasks:**

1. Export cycling metrics to Grafana
2. Create Grafana dashboard for cycling operations
3. Configure alerting rules (drain timeout, API failures, high I/O)
4. Implement cycling operation logging
5. Create runbook for common issues

**Deliverables:**

- Grafana dashboard
- Alert definitions
- Runbook documentation

---

### Phase 5: Production Rollout (Weeks 9-10)

**Objective:** Deploy automation to production clusters

**Tasks:**

1. Pilot run on non-production cluster (manual trigger)
2. Address issues discovered during pilot
3. Enable scheduled cycling for non-production
4. Monitor for 2 weeks, iterate on issues
5. Pilot run on development cluster
6. Enable scheduled cycling for development
7. Final review and approval
8. Enable scheduled cycling for production

**Deliverables:**

- Production-ready automation
- Lessons learned document
- Operational handoff

---

## Risk Mitigation

### Critical Safety Measures

1. **Quorum Protection:**
   - Never reduce server nodes below 3 - we can allow 1 server node for the nonproduction cluster
   - Validate etcd health after each server change

2. **Capacity Protection:**
   - Never reduce agent capacity below current utilization
   - Ensure N+1 capacity before removing agents

3. **Rollback Capability:**
   - Manual approval gates in pipeline
   - Ability to stop cycling mid-process
   - Keep old nodes cordoned but not deleted for quick rollback

4. **Dry-Run Mode:**
   - Pipeline parameter to simulate cycling without making changes
   - Validate logic before production execution

5. **Gradual Rollout:**
   - Start with non-critical clusters
   - Increase automation scope incrementally

6. **Emergency Stop:**
   - Pipeline cancellation immediately stops all operations
   - Documented procedure to manually uncordon nodes

---

## Success Criteria

**Automation:**

- [ ] Cluster cycling completes without manual intervention
- [ ] Pipeline runs on schedule during evening hours
- [ ] All health checks pass pre- and post-cycling

**Zero Downtime:**

- [ ] No service disruptions during cycling
- [ ] All pods successfully rescheduled
- [ ] Application endpoints remain available

**Reliability:**

- [ ] I/O delays remain below 50% during provisioning
- [ ] API call retry logic handles transient failures
- [ ] DNS propagation validated before node join

**Observability:**

- [ ] Real-time dashboard shows cycling progress
- [ ] Alerts trigger for anomalies
- [ ] Comprehensive logs for troubleshooting

**Maintainability:**

- [ ] Clear documentation for operation and troubleshooting
- [ ] Diagnostic tools available for common issues
- [ ] Runbook covers known failure scenarios

---

## Appendix: Helper Functions to Implement

### A. Cluster Health Functions

```powershell
function Test-ClusterHealth
function Get-UnhealthyPods
function Get-ClusterCapacity
function Test-EtcdClusterHealth
function Test-PodDisruptionBudgets
```

### B. Node Management Functions

```powershell
function Wait-K8NodeReady
function Wait-AllAgentsReady
function Test-NoPodsSchedulingToNodes
function Get-PodsOnNode
```

### C. Storage Management Functions

```powershell
function Get-BalancedStoragePool
function Get-ProxmoxStorageCapacity
function Test-StorageCapacity
```

### D. Network Functions

```powershell
function Wait-DnsRecord
function Invoke-DnsRefresh
function Test-UnifiApiAvailable
function Test-ProductionServicesAvailable
```

### E. Monitoring Functions

```powershell
function Start-NodeDrainWithMonitoring
function Get-DrainBlockersDiagnostics
function Get-ProxmoxStorageIOMetrics
function Export-CyclingMetrics
```

---

## Next Steps

1. **Review this plan** with stakeholders
2. **Prioritize problem solutions** based on urgency
3. **Allocate resources** for implementation phases
4. **Set up development environment** for testing
5. **Begin Phase 1 implementation**

---

**Document Version:** 1.0
**Last Updated:** 2026-01-28
**Author:** Claude Code (RKE2 Automation Assistant)
