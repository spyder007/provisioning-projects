# Controlled Rolling Update Strategy

## Problem Statement

### Original Age-Based Approach (Flawed)

The initial implementation used a simple age threshold:
- **Cycle all nodes older than N days** (e.g., 14 days)

**Critical Issue:** If the pipeline runs infrequently (e.g., every 3 weeks), then by the time it runs:
- **Week 1:** No nodes need cycling (all < 14 days old)
- **Week 2:** No nodes need cycling (all < 14 days old)
- **Week 3:** **ALL nodes** need cycling (all > 14 days old)

**Problems:**
1. ❌ All nodes cycled at once (defeats rolling update purpose)
2. ❌ Version inconsistency during transition
3. ❌ High impact window (all old nodes removed simultaneously)
4. ❌ Unpredictable execution time
5. ❌ Potential capacity issues

## Solution: Controlled Batch Cycling

### New Approach: Age + Count Limit

Cycle only the **N oldest nodes** that exceed the age threshold per pipeline run.

```
MaxAgeDays = 14    (nodes must be older than this to be candidates)
MaxPerRun = 2      (cycle at most 2 nodes per run)
```

**Example Timeline (6 agents, MaxAgentsPerRun=2, running every 3 weeks):**

| Week | Pipeline Run | Agents > 14 days | Agents Cycled | Result |
|------|--------------|------------------|---------------|--------|
| 0    | Initial      | 0                | 0             | All agents fresh |
| 3    | Run 1        | 6 (all)          | 2 oldest      | 4 old, 2 new |
| 6    | Run 2        | 4 old            | 2 oldest      | 2 old, 4 new |
| 9    | Run 3        | 2 old            | 2 oldest      | 0 old, 6 new |
| 12   | Run 4        | 0                | 0             | All agents fresh |

**Benefits:**
- ✅ Controlled batch sizes (predictable impact)
- ✅ Rolling updates maintained (never all at once)
- ✅ Version consistency (gradual rollout)
- ✅ Predictable execution time
- ✅ Eventual freshness (all nodes get cycled over time)

## Implementation

### New Function: Get-Rke2NodesToCycle

```powershell
Get-Rke2NodesToCycle `
    -ClusterName "nonprod" `
    -NodeType "agent" `
    -MaxAgeDays 14 `
    -MaxCount 2  # Limit to 2 oldest nodes
```

**Features:**
- Filters nodes by age threshold (> MaxAgeDays)
- Filters by node type (server, agent, or all)
- Sorts by age (oldest first)
- Limits to MaxCount nodes
- Returns detailed info (Name, Age, CreationTime, Status, Roles)

### Updated Orchestration Functions

#### Invoke-Rke2ServerCycling

```powershell
Invoke-Rke2ServerCycling `
    -ClusterName "nonprod" `
    -DnsDomain "gerega.net" `
    -VmSize "med" `
    -MaxAgeDays 14 `
    -MaxServersPerRun 1 `  # NEW: Limit to 1 server per run
    -MaxConcurrentProvision 1
```

**Parameters:**
- `MaxServersPerRun` - Maximum servers to cycle per pipeline run
  - `0` = unlimited (cycle all aged servers)
  - `1` = cycle 1 server at a time (default for prod)
  - `2+` = cycle multiple servers per run

#### Invoke-Rke2AgentCycling

```powershell
Invoke-Rke2AgentCycling `
    -ClusterName "nonprod" `
    -DnsDomain "gerega.net" `
    -VmSize "large" `
    -MaxAgeDays 14 `
    -MaxAgentsPerRun 2 `  # NEW: Limit to 2 agents per run
    -MaxConcurrentProvision 1
```

**Parameters:**
- `MaxAgentsPerRun` - Maximum agents to cycle per pipeline run
  - `0` = unlimited (cycle all aged agents)
  - `1` = cycle 1 agent at a time (conservative)
  - `2-3` = cycle multiple agents per run (balanced)

## Pipeline Configuration

### Nonprod Cluster
```yaml
maxServersPerRun: 1  # Cycle 1 server per run
maxAgentsPerRun: 2   # Cycle 2 agents per run
```
- **Schedule:** Every 3 weeks
- **Time:** Completes in ~2-3 hours
- **Impact:** Minimal, controlled

### Internal Cluster
```yaml
maxServersPerRun: 1  # Cycle 1 server per run
maxAgentsPerRun: 2   # Cycle 2 agents per run
```
- **Schedule:** Every 3 weeks
- **Time:** Completes in ~2-3 hours
- **Impact:** Minimal, controlled

### Production Cluster
```yaml
maxServersPerRun: 1  # Cycle 1 server per run
maxAgentsPerRun: 1   # Cycle 1 agent per run (extra conservative)
```
- **Schedule:** Every 3 weeks
- **Time:** Completes in ~1-2 hours
- **Impact:** Minimal, extra conservative

## Scheduling Strategy

### Recommended Schedule: Every 3 Weeks

**Why 3 weeks?**
- Nodes reach 14 days old → eligible for cycling
- Pipeline runs at week 3 → cycles oldest N nodes
- Gradual rollout over multiple runs
- Balances freshness vs. frequency

**Example: 6-agent cluster with MaxAgentsPerRun=2**

| Run | Week | Agents Cycled | Total New | Time Since Last Cycle |
|-----|------|---------------|-----------|----------------------|
| 1   | 3    | 2 oldest      | 2/6       | 3 weeks              |
| 2   | 6    | 2 oldest      | 4/6       | 3 weeks              |
| 3   | 9    | 2 oldest      | 6/6       | 3 weeks              |
| 4   | 12   | 0 (all fresh) | 6/6       | 3 weeks              |

**Result:** All nodes cycled every 9 weeks, but only 2 at a time.

### Alternative: Every 2 Weeks

**Why 2 weeks?**
- More frequent updates
- Faster rollout of new versions
- Shorter window between cycles

**Example: 6-agent cluster with MaxAgentsPerRun=2**

| Run | Week | Agents Cycled | Total New | Time Since Last Cycle |
|-----|------|---------------|-----------|----------------------|
| 1   | 2    | 0 (too new)   | 0/6       | 2 weeks              |
| 2   | 4    | 2 oldest      | 2/6       | 2 weeks              |
| 3   | 6    | 2 oldest      | 4/6       | 2 weeks              |
| 4   | 8    | 2 oldest      | 6/6       | 2 weeks              |
| 5   | 10   | 0 (all fresh) | 6/6       | 2 weeks              |

**Trade-off:** More frequent runs but faster version propagation.

## Version Consistency

### Problem: Version Drift

If all nodes are cycled at once:
- Old nodes: RKE2 v1.28.5
- New nodes: RKE2 v1.29.0
- **Issue:** Mixed versions during transition period

### Solution: Gradual Rollout

Cycling N nodes at a time:
- Week 3: 2 nodes on v1.29.0, 4 nodes on v1.28.5
- Week 6: 4 nodes on v1.29.0, 2 nodes on v1.28.5
- Week 9: 6 nodes on v1.29.0, 0 nodes on v1.28.5

**Benefits:**
- Gradual version migration
- Time to validate new version on subset
- Easy rollback if issues detected
- Reduced blast radius

## Capacity Planning

### Server Cycling (3 servers, MaxServersPerRun=1)

| Run | Servers | Old | New | Quorum |
|-----|---------|-----|-----|--------|
| 0   | Start   | 3   | 0   | 3/3 ✓  |
| 1   | After 1 | 2   | 1   | 3/3 ✓  |
| 2   | After 2 | 1   | 2   | 3/3 ✓  |
| 3   | After 3 | 0   | 3   | 3/3 ✓  |

**Key:** Always maintain N+1 during cycling (add before remove).

### Agent Cycling (6 agents, MaxAgentsPerRun=2)

| Run | Agents | Old | New | Capacity |
|-----|--------|-----|-----|----------|
| 0   | Start  | 6   | 0   | 100%     |
| 1   | +2     | 6   | 2   | 133%     |
| 1   | -2     | 4   | 2   | 100%     |
| 2   | +2     | 4   | 4   | 133%     |
| 2   | -2     | 2   | 4   | 100%     |
| 3   | +2     | 2   | 6   | 133%     |
| 3   | -2     | 0   | 6   | 100%     |

**Key:** Temporary capacity increase during cycling (good for safety).

## Tuning Guidelines

### Conservative (Production)
```yaml
maxServersPerRun: 1
maxAgentsPerRun: 1
```
- Slowest rollout
- Lowest risk
- Longest time to full refresh
- **Use for:** Critical production clusters

### Balanced (Internal/Nonprod)
```yaml
maxServersPerRun: 1
maxAgentsPerRun: 2
```
- Moderate rollout speed
- Balanced risk
- Reasonable refresh time
- **Use for:** Non-critical environments

### Aggressive (Dev/Test)
```yaml
maxServersPerRun: 2
maxAgentsPerRun: 3
```
- Fast rollout
- Higher risk
- Quick refresh
- **Use for:** Development clusters (not recommended for now)

### Unlimited (Emergency)
```yaml
maxServersPerRun: 0  # 0 = unlimited
maxAgentsPerRun: 0   # 0 = unlimited
```
- Cycles all aged nodes at once
- Highest risk
- **Use for:** Emergency updates only

## Monitoring

### Track Cycling Progress

After each pipeline run:

```powershell
# Check node ages
Get-ClusterInfo -ClusterName "nonprod" |
    Select-Object Name, Age, Roles |
    Sort-Object Age -Descending

# Example output:
# Name              Age   Roles
# ----              ---   -----
# gk-nonprod-agt-003  21.3  <none>
# gk-nonprod-agt-004  21.2  <none>
# gk-nonprod-agt-001  1.2   <none>
# gk-nonprod-agt-002  1.1   <none>
```

### Expected Patterns

**Healthy Pattern:** Mix of old and new nodes gradually trending toward all new
```
Week 3:  [OLD OLD OLD OLD NEW NEW]
Week 6:  [OLD OLD NEW NEW NEW NEW]
Week 9:  [NEW NEW NEW NEW NEW NEW]
```

**Problem Pattern:** No nodes cycling (check MaxAgeDays threshold)
```
Week 3:  [OLD OLD OLD OLD OLD OLD]
Week 6:  [OLD OLD OLD OLD OLD OLD]
```

## Migration Path

### From V1 to V2 (Age-Based to Controlled)

**Step 1:** Deploy V2 pipelines with conservative limits
```yaml
maxServersPerRun: 1
maxAgentsPerRun: 1
```

**Step 2:** Run first cycle, observe behavior

**Step 3:** Gradually increase limits if desired
```yaml
maxServersPerRun: 1
maxAgentsPerRun: 2  # Increase from 1 to 2
```

**Step 4:** Monitor and tune based on results

### Rollback Plan

If V2 causes issues, temporarily set to unlimited:
```yaml
maxServersPerRun: 0
maxAgentsPerRun: 0
```

This reverts to V1 behavior (cycle all aged nodes).

## Summary

### Key Improvements

1. **Controlled Batching:** Only cycle N oldest nodes per run
2. **Version Consistency:** Gradual rollout prevents drift
3. **Predictable Impact:** Known number of nodes per run
4. **Flexible Tuning:** Adjust limits per cluster/environment
5. **Eventual Freshness:** All nodes eventually get cycled

### Recommended Settings

| Cluster    | Servers | Agents | Schedule     | Rationale                    |
|------------|---------|--------|--------------|------------------------------|
| Production | 1       | 1      | Every 3 weeks | Most conservative            |
| Internal   | 1       | 2      | Every 3 weeks | Balanced approach            |
| Nonprod    | 1       | 2      | Every 3 weeks | Same as internal             |

### Trade-offs

| Setting          | Pros                        | Cons                         |
|------------------|-----------------------------|------------------------------|
| Low MaxPerRun    | Lower risk, gradual rollout | Slower updates, more runs    |
| High MaxPerRun   | Faster updates, fewer runs  | Higher risk, larger impact   |
| Frequent runs    | Faster version propagation  | More overhead, more changes  |
| Infrequent runs  | Less overhead               | Slower version propagation   |

---

**Implementation Date:** 2026-01-30
**Status:** Complete
**Next Steps:** Test with dry run mode
