# RKE2 Version Control

## Overview

This document explains how to control which RKE2 version is installed during node provisioning, allowing you to:

- Pin clusters to specific RKE2 versions
- Test new versions in non-production environments before production rollout
- Prevent unexpected version upgrades during node cycling
- Maintain version consistency across cluster nodes

## Version Control Mechanisms

RKE2 version can be controlled at multiple levels:

### 1. Pipeline Level (Recommended for Production)

Set version parameters in pipeline YAML files for cluster-wide version control.

### 2. Function Level

Pass version parameters when calling PowerShell provisioning functions directly.

### 3. Environment Variables

Set environment variables for Packer builds (advanced usage).

## Configuration Options

### rke2Version Parameter

Specifies an exact RKE2 version to install.

**Format:** `v{major}.{minor}.{patch}+rke2r{release}`

**Examples:**

- `v1.28.5+rke2r1`
- `v1.29.3+rke2r1`
- `v1.30.1+rke2r1`

**When to use:**

- Production clusters requiring version stability
- Testing specific versions
- Maintaining version consistency during troubleshooting

**Priority:** When `rke2Version` is set, it takes precedence over `rke2Channel`.

### rke2Channel Parameter

Specifies a release channel or version stream.

**Valid values:**

- `stable` - Latest stable release (default)
- `latest` - Most recent release (may include pre-releases)
- `testing` - Testing/development releases
- `v1.28` - Latest patch in v1.28.x series
- `v1.29` - Latest patch in v1.29.x series
- `v1.30` - Latest patch in v1.30.x series

**When to use:**

- Development/test environments where automatic updates are acceptable
- Tracking specific minor version series (e.g., v1.28)
- Initial cluster deployment

**Default:** `stable`

## Finding Available Versions

### List All Available Versions

Visit the RKE2 releases page:
https://github.com/rancher/rke2/releases

### Get Current Stable Version

```bash
curl -s https://update.rke2.io/v1-release/channels | grep -A 2 '"name":"stable"'
```

### Get Latest Version in a Channel

```bash
# Stable channel
curl -s https://update.rke2.io/v1-release/channels/stable

# Specific minor version
curl -s https://update.rke2.io/v1-release/channels/v1.28
```

### Check Installed Version on a Node

```bash
# SSH into node
sudo rke2 --version
```

## Usage Examples

### Example 1: Production Cluster with Pinned Version

**Pipeline Configuration** ([pipeline-cycle-prod-v2.yaml](D:\ops\ops-automation.devops\pipeline-cycle-prod-v2.yaml)):

```yaml
parameters:
  clusterName: production
  rke2Version: "v1.28.5+rke2r1" # Pin to specific version
  rke2Channel: "stable" # Ignored when rke2Version is set
```

**Result:** All new production nodes will use RKE2 v1.28.5+rke2r1, regardless of what's in the stable channel.

### Example 2: Nonprod Cluster Tracking Stable Channel

**Pipeline Configuration** ([pipeline-cycle-nonprod-v2.yaml](D:\ops\ops-automation.devops\pipeline-cycle-nonprod-v2.yaml)):

```yaml
parameters:
  clusterName: nonprod
  rke2Version: "" # Empty - use channel
  rke2Channel: "stable" # Track stable channel
```

**Result:** New nonprod nodes will use whatever version is currently in the stable channel.

### Example 3: Testing New Version Before Production

**Step 1 - Deploy to Nonprod:**

```yaml
# pipeline-cycle-nonprod-v2.yaml
parameters:
  clusterName: nonprod
  rke2Version: "v1.29.3+rke2r1" # Test new version
```

**Step 2 - Validate in Nonprod:**
Run tests, validate functionality, monitor for issues.

**Step 3 - Promote to Production:**

```yaml
# pipeline-cycle-prod-v2.yaml
parameters:
  clusterName: production
  rke2Version: "v1.29.3+rke2r1" # Same tested version
```

### Example 4: Tracking Minor Version Series

**Pipeline Configuration:**

```yaml
parameters:
  clusterName: internal
  rke2Version: "" # Empty - use channel
  rke2Channel: "v1.28" # Track latest v1.28.x
```

**Result:** New nodes get the latest patch release in the v1.28 series (e.g., v1.28.5, v1.28.6, etc.)

### Example 5: PowerShell Function Usage

**Provision with specific version:**

```powershell
Add-PxNodeToRke2Cluster `
    -ClusterName "production" `
    -DnsDomain "gerega.net" `
    -VmSize "large" `
    -NodeType "agent" `
    -rke2Version "v1.28.5+rke2r1"
```

**Provision with channel:**

```powershell
Add-PxNodeToRke2Cluster `
    -ClusterName "nonprod" `
    -DnsDomain "gerega.net" `
    -VmSize "large" `
    -NodeType "agent" `
    -rke2Channel "stable"
```

## Pipeline Parameters

All cluster cycling pipelines now support these parameters:

| Parameter     | Type   | Default    | Description                                                                              |
| ------------- | ------ | ---------- | ---------------------------------------------------------------------------------------- |
| `rke2Version` | string | `""`       | Specific RKE2 version (e.g., "v1.28.5+rke2r1"). Takes precedence over rke2Channel.       |
| `rke2Channel` | string | `"stable"` | RKE2 release channel (stable, latest, testing, or v1.xx). Ignored if rke2Version is set. |

## Version Upgrade Strategy

### Controlled Version Rollout

The controlled rolling update strategy (MaxServersPerRun/MaxAgentsPerRun) works perfectly with version control:

**Scenario:** Upgrading from v1.28.5 to v1.29.3

**Week 0:** All nodes on v1.28.5

```yaml
rke2Version: "v1.28.5+rke2r1"
```

**Week 3:** Change version, pipeline cycles 2 oldest agents

```yaml
rke2Version: "v1.29.3+rke2r1" # New version
maxAgentsPerRun: 2
```

Result: 2 agents on v1.29.3, 4 agents on v1.28.5

**Week 6:** Pipeline cycles next 2 oldest agents
Result: 4 agents on v1.29.3, 2 agents on v1.28.5

**Week 9:** Pipeline cycles final 2 agents
Result: 6 agents on v1.29.3, 0 agents on v1.28.5

**Benefits:**

- Gradual rollout allows validation
- Easy to pause if issues detected
- Can roll back by changing version parameter
- Minimal blast radius per run

### Emergency Version Pinning

If a bad version is detected:

1. **Immediately update pipeline:**

   ```yaml
   rke2Version: "v1.28.5+rke2r1" # Roll back to known good
   ```

2. **Stop any running pipelines**

3. **Run pipeline to cycle remaining old-version nodes**

## Version Consistency Validation

### Check Current Cluster Versions

```powershell
# Get all node versions
Get-ClusterInfo -ClusterName "production" |
    Select-Object Name, Age, Roles, @{
        Name='RKE2Version'
        Expression={
            kubectl get node $_.Name -o jsonpath='{.status.nodeInfo.kubeletVersion}'
        }
    } | Format-Table
```

### Expected Output During Gradual Rollout

```
Name                  Age  Roles              RKE2Version
----                  ---  -----              -----------
gk-prod-agt-001       21.3 <none>             v1.28.5+rke2r1
gk-prod-agt-002       21.2 <none>             v1.28.5+rke2r1
gk-prod-agt-003       1.2  <none>             v1.29.3+rke2r1
gk-prod-agt-004       1.1  <none>             v1.29.3+rke2r1
```

## Implementation Architecture

### Flow Diagram

```
Pipeline Parameters (YAML)
    │
    ├─► rke2Version: "v1.28.5+rke2r1"
    └─► rke2Channel: "stable"
            │
            ▼
Invoke-Rke2ServerCycling / Invoke-Rke2AgentCycling
            │
            ▼
Add-PxNodeToRke2Cluster
            │
            ▼
New-PxRke2ClusterNode
            │
            ▼
Packer Build (null.pkr.hcl)
    │
    ├─► -var "rke2_version=..."
    └─► -var "rke2_channel=..."
            │
            ▼
Install Scripts (install-server.sh / install-agent.sh)
    │
    ├─► INSTALL_RKE2_VERSION (environment variable)
    └─► INSTALL_RKE2_CHANNEL (environment variable)
            │
            ▼
RKE2 Installer (get.rke2.io)
            │
            ▼
Installed RKE2 Binary
```

### Modified Files

1. **Packer Template** ([null.pkr.hcl](d:\ops\provisioning-projects\templates\proxmox\rke-quick\null.pkr.hcl))
   - Added `rke2_version` variable
   - Added `rke2_channel` variable
   - Passes as environment variables to shell provisioner

2. **Install Scripts**
   - [install-server.sh](d:\ops\provisioning-projects\templates\proxmox\rke-quick\scripts\install-server.sh)
   - [install-agent.sh](d:\ops\provisioning-projects\templates\proxmox\rke-quick\scripts\install-agent.sh)
   - Added version configuration logging
   - RKE2 installer respects INSTALL_RKE2_VERSION and INSTALL_RKE2_CHANNEL

3. **PowerShell Functions** ([Rke2-ProxmoxProvisioning.psm1](d:\ops\provisioning-projects\Rke2-ProxmoxProvisioning.psm1))
   - `New-PxRke2ClusterNode` - Base provisioning function
   - `Add-PxNodeToRke2Cluster` - Node addition wrapper
   - `Invoke-Rke2ServerCycling` - Server orchestration
   - `Invoke-Rke2AgentCycling` - Agent orchestration

4. **Pipeline Templates**
   - [template-clustercycle-v2.yaml](D:\ops\ops-automation.devops\template-clustercycle-v2.yaml)
   - Added `rke2Version` and `rke2Channel` parameters
   - Passes to orchestration functions

## Best Practices

### Production Clusters

1. **Always pin to specific versions** in production

   ```yaml
   rke2Version: "v1.28.5+rke2r1"
   ```

2. **Test version upgrades** in nonprod first
3. **Use controlled rolling updates** with small batch sizes

   ```yaml
   maxServersPerRun: 1
   maxAgentsPerRun: 1
   ```

4. **Document version changes** in pipeline commit messages
5. **Monitor new versions** for at least 2 weeks in nonprod

### Nonprod/Internal Clusters

1. **Pin to specific versions** for stability during testing

   ```yaml
   rke2Version: "v1.28.5+rke2r1"
   ```

2. **Or track stable channel** for automatic updates

   ```yaml
   rke2Version: ""
   rke2Channel: "stable"
   ```

3. **Use larger batch sizes** for faster rollout
   ```yaml
   maxAgentsPerRun: 2
   ```

### Development Clusters

1. **Track latest channel** for early testing

   ```yaml
   rke2Channel: "latest"
   ```

2. **Or track specific minor version** series
   ```yaml
   rke2Channel: "v1.29"
   ```

## Version Compatibility

### Kubernetes Version Skew Policy

RKE2 follows Kubernetes version skew policy:

- **Control plane** can be N+1 or N-1 minor version of other control plane nodes
- **Agents** must be within N-1 minor version of control plane

**Example - Safe During Rolling Update:**

- Control Plane: v1.28.x
- New Agent: v1.28.x or v1.29.x ✓

**Example - Unsafe:**

- Control Plane: v1.28.x
- New Agent: v1.30.x ✗ (too far ahead)

### Upgrading Control Plane First

Always upgrade control plane before agents:

1. **Servers first:**

   ```yaml
   skipAgentCycling: true # Only cycle servers
   rke2Version: "v1.29.3+rke2r1"
   ```

2. **Wait for completion and validation**

3. **Then agents:**
   ```yaml
   skipServerCycling: true # Only cycle agents
   rke2Version: "v1.29.3+rke2r1"
   ```

## Troubleshooting

### Version Mismatch After Upgrade

**Symptom:** Nodes showing different versions after cycling

**Check:**

```powershell
Get-ClusterInfo -ClusterName "production" |
    Select-Object Name, Age, @{
        Name='Version'
        Expression={kubectl get node $_.Name -o jsonpath='{.status.nodeInfo.kubeletVersion}'}
    }
```

**Resolution:** Update pipeline parameter and cycle remaining nodes.

### Installation Fails with Version Error

**Symptom:** Packer build fails during RKE2 installation

**Common causes:**

1. Invalid version format (check spelling/format)
2. Version doesn't exist (check releases page)
3. Network issues accessing download

**Check Packer output:**

```
=== RKE2 Version Configuration ===
Installing specific version: v1.28.5+rke2r1
```

**Verify version exists:**

```bash
curl -s https://github.com/rancher/rke2/releases | grep "v1.28.5+rke2r1"
```

### Channel Not Working

**Symptom:** Using channel but getting unexpected version

**Check:**

```bash
# See what version channel resolves to
curl -s https://update.rke2.io/v1-release/channels/stable
```

**Resolution:** If you need predictable versions, switch to pinning specific versions instead of channels.

## Migration from Automatic Updates

### Current State

If you previously used the stable channel without pinning:

```yaml
# Old behavior - automatic updates
rke2Version: ""
rke2Channel: "stable"
```

### Recommended Migration

**Step 1:** Check current versions in all clusters

```powershell
@("production", "internal", "nonprod") | ForEach-Object {
    Write-Host "`nCluster: $_" -ForegroundColor Cyan
    Get-ClusterInfo -ClusterName $_ | Select-Object Name, @{
        Name='Version'
        Expression={kubectl get node $_.Name -o jsonpath='{.status.nodeInfo.kubeletVersion}'}
    } | Format-Table
}
```

**Step 2:** Pin production to current version

```yaml
# Production
rke2Version: "v1.28.5+rke2r1" # Whatever version is currently running
```

**Step 3:** Test new versions in nonprod

```yaml
# Nonprod
rke2Version: "v1.29.3+rke2r1" # Newer version for testing
```

**Step 4:** After validation, upgrade production

```yaml
# Production
rke2Version: "v1.29.3+rke2r1" # Promote tested version
```

## Summary

RKE2 version control provides:

- **Predictability:** Know exactly which version will be installed
- **Safety:** Test versions before production deployment
- **Consistency:** Maintain version alignment across nodes
- **Control:** Decide when to upgrade, not automatic
- **Rollback capability:** Easy to revert to previous versions

Combined with controlled rolling updates (MaxServersPerRun/MaxAgentsPerRun), this provides a robust, production-grade cluster management strategy.

---

**Implementation Date:** 2026-01-30
**Status:** Complete
**Related Documentation:**

- [Controlled Rolling Updates](./controlled-rolling-updates.md)
- [Phase 2 Implementation Summary](./phase2-implementation-summary.md)
- [Pipeline Documentation](D:\ops\ops-automation.devops\PIPELINE-CLUSTER-CYCLING-V2.md)
