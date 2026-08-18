# Current State Survey

Ground truth as of 2026-07-22. This is read-only research — nothing in the
repo was changed to produce this document. Line numbers/counts will drift as
the refactor proceeds; treat this as a snapshot, not a live reference.

## Repo layout

```
d:\ops\provisioning-projects\
├── Create-NewPxBuildAgent.ps1        # 71 lines  — build-agent entrypoint script
├── Delete-OldBuildAgents.ps1         # 74 lines
├── Disable-OldBuildAgents.ps1        # 88 lines
├── Proxmox-Provisioning.psm1         # 435 lines — generic Proxmox+Packer "clone template, provision" module
├── Proxmox-Wrapper.psm1              # 1157 lines — low-level Proxmox VE API wrapper (Corsinvest.ProxmoxVE.Api)
├── Rke2-ProxmoxProvisioning.psm1     # 3266 lines — RKE2 cluster lifecycle (the big one)
├── Run-Tests.ps1                     # 159 lines — Pester test runner wrapper
├── Unifi.psm1                        # 628 lines — internal Unifi IP-manager API client
├── Verify-IPs.ps1                    # 21 lines  — stale Hyper-V-era diagnostic script (dead code)
├── README.md                         # stale, still framed around Hyper-V
├── msBuildAgentVmSettings.json       # VM-size settings for build agents
├── settings/                         # gitignored; pmxblack.json, pmxblue.json, pxhp.json — LIVE plaintext API tokens
├── templates/                        # Packer templates (buildagents/, proxmox/rke-quick/, proxmox/ubuntu-base/)
├── tests/                            # Pester tests — Rke2-ProxmoxProvisioning.Tests.ps1 + README.md
├── test-results/                     # Pester output
└── docs/                             # planning docs (untracked before this refactor plan)
```

`templates/buildagents/lib/virtual-environments` is a git submodule
(`actions/runner-images`) — third-party, consumed read-only, out of scope
for this refactor.

## `Rke2-ProxmoxProvisioning.psm1` (3,266 lines) — function inventory

No `#region` markers, no `Export-ModuleMember` — every function below is
implicitly public. Order as they appear in the file:

| Line | Function | Purpose |
|---|---|---|
| 1 | `Add-PxNodeToRke2Cluster` | Public entry: provisions a node, updates Unifi DNS pools if `-useUnifi` |
| 122 | `New-PxRke2ClusterNode` | Core provisioning (~330 lines): pick node name/number, request MAC+IP from Unifi, balance Proxmox host/storage, clone template, render `secrets.pkrvars.hcl`, generate agent/server config, wait for guest agent, shell out to `packer build`, cleanup on failure |
| 453 | `Remove-NodeFromPxRke2Cluster` | Drain, remove DNS, delete k8s node object, delete VM/Unifi client |
| 605 | `Get-PodsOnNode` | `kubectl get pods` on a node, parsed |
| 653 | `Get-PDBBlockers` | PodDisruptionBudgets blocking eviction |
| 719 | `Start-NodeDrainWithMonitoring` | Async `kubectl drain` as background job w/ polling |
| 897 | `New-Rke2AgentConfig` | Renders `agent-config.yaml` via `powershell-yaml` |
| 941 | `New-Rke2ServerConfig` | Renders `server-config.yaml` via `powershell-yaml` |
| 992 | `Get-ClusterInfo` | Reads `$clusterStorage\$clusterName\info.json`/`remote.yaml` |
| 1057 | `Get-Rke2AgedNodes` | Filters nodes by creation age |
| 1082 | `Get-Rke2NodesToCycle` | N oldest nodes of a type, batch-limited |
| ~1170s | `Get-Rke2NodeMachineName` | Builds machine name from prefix/cluster/type/number |
| 1205 | `Get-ClusterVmPrefix` | `"{nodePrefix}-{clusterName}"` |
| 1213 | `Get-PxVmSettings` | Hard-coded cores/memory table for small/med/large |
| ~1250–1298 | `Test-ClusterConnectionInfo`, `Test-ClusterInfo`, `Invoke-K8Command`, `Invoke-K8CommandJson` | Thin `kubectl` shell-out wrappers |
| 1299 | `Get-PxRke2Settings` | Cached accessor, delegates to `Get-PxRke2SettingsFromEnvironment` |
| 1321 | `Set-PxRke2Settings` | Writes to `$env:` + persisted User-scope registry |
| 1409 | `Export-PxProvisioningSettings` | Serializes settings to `settings/*.json` |
| 1445 | `Import-PxProvisioningSettings` | Reverse — the de facto profile-switch mechanism |
| 1498 | `Get-PxRke2SettingsFromEnvironment` | The actual env-var reader (18 vars, see below) |
| 1635 | `Wait-K8NodeReady` | Poll node Ready condition |
| 1704 | `Wait-AllAgentsReady` | Poll all agent nodes Ready |
| 1767 | `Get-UnhealthyPods` | Cluster-wide non-Running/Succeeded pods |
| 1808 | `Test-ClusterHealth` | Connectivity + readiness + unhealthy pods |
| 1883 | `Test-EtcdClusterHealth` | Server-node readiness as etcd-quorum proxy |
| 1952 | `Get-ProxmoxStorageCapacity` | Proxmox storage status → GB/percent-free |
| 2062 | `Test-ClusterReadyForCycling` | ~300-line pre-flight checklist |
| 2365 | `Get-ClusterCyclingStatus` | Cycling status snapshot |
| 2489 | `Get-DrainBlockersDiagnostics` | Diagnose stuck/failed drains |
| 2627 | `Test-ProxmoxStorageCapacity` | Boolean wrapper around storage capacity |
| 2666 | `Get-ClusterNodeInfo` | Wrapper around `Get-ClusterInfo` |
| 2682 | `Get-ClusterCapacity` | CPU/memory capacity & utilization |
| 2783 | `Test-ProductionServicesAvailable` | Unifi API + optional OIDC discovery check |
| 2836 | `Invoke-Rke2ServerCycling` | Top-level orchestrator: add servers, wait ready, check etcd, remove old maintaining quorum ≥3 |
| 3018 | `Invoke-Rke2AgentCycling` | Top-level orchestrator: add agents, cordon+drain+remove old, validate health between steps |
| 3258 | `Test-Imports` | Force-imports sibling modules via **relative path** `./` — assumes CWD == repo root |

**Talks to Proxmox only through `Proxmox-Wrapper.psm1`**, never directly.
Every wrapper function independently calls `Invoke-ProxmoxLogin` — no shared
session/ticket is threaded through call chains. VM provisioning shells out to
the `packer` CLI via `Invoke-Expression` against
`templates\proxmox\rke-quick\null.pkr.hcl`.

## Other first-party PowerShell files

| File | Lines | Purpose |
|---|---|---|
| `Proxmox-Wrapper.psm1` | 1157 | Login, VM clone/start/stop/resize/tag/remove, node/storage balancing, task polling, `PX_*` settings |
| `Proxmox-Provisioning.psm1` | 435 | Generic clone+Packer-provision for non-RKE2 VMs: `Build-PXUbuntuTemplate`, `Copy-PXUbuntuTemplateAndProvision`, `Set-PxVmTags`, `Remove-PxVm`, a **second, differently-scoped copy** of `Test-Imports` |
| `Unifi.psm1` | 628 | OAuth2 client for the internal Unifi IP-manager API: `Get-AuthToken`, `Invoke-ProvisionUnifiClient`, `Get-ClusterDns`/`Update-ClusterDns`, `Invoke-UnifiApiWithRetry`, `Test-UnifiApiAvailable` |
| `Create-NewPxBuildAgent.ps1` | 71 | Builds a VM name from date, loads `msBuildAgentVmSettings.json`, calls `Copy-PXUbuntuTemplateAndProvision` |
| `Delete-OldBuildAgents.ps1` | 74 | Deletes aged build-agent VMs |
| `Disable-OldBuildAgents.ps1` | 88 | Cordons aged agents in the Azure DevOps agent pool |
| `Verify-IPs.ps1` | 21 | **Dead code** — references `get-vm -ComputerName hyperv03`, pre-Proxmox era |
| `Run-Tests.ps1` | 159 | Pester 5.x runner wrapper: installs Pester if missing, `-TestType All\|Unit\|Integration`, NUnit/JaCoCo output |

Templates under `templates/proxmox/*` and `templates/buildagents/*` contain
no PowerShell — only shell scripts and Packer HCL/user-data. All PowerShell
orchestration lives at the repo root.

## Environment variable configuration (18 vars, 3 duplicated fallback families)

Pattern repeated inline, per variable, in three different "Get-*FromEnvironment"
functions (not via a shared helper):

1. Check `$env:VARNAME` (process scope)
2. Fall back to `[System.Environment]::GetEnvironmentVariable('VARNAME', [System.EnvironmentVariableTarget]::User)` (persisted registry)
3. Fall back to a hard-coded default

| Variable | Module | Default if unset |
|---|---|---|
| `PX_HOSTS_AND_PORTS` | Proxmox-Wrapper.psm1 | `192.168.1.1:8006` |
| `PX_API_TOKEN` | Proxmox-Wrapper.psm1 | `""` (secret) |
| `RKE2_PROVISION_CLUSTER_STORAGE` | Rke2-ProxmoxProvisioning.psm1 | `Resolve-Path "./rke2-servers"` |
| `RKE2_PROVISION_SECRETS_FILE` | Rke2-ProxmoxProvisioning.psm1 | `Resolve-Path "./rke2-servers/secrets.pkrvars.hcl"` (looks unused — see phase 1) |
| `RKE2_PROVISION_NODE_PREFIX` | Rke2-ProxmoxProvisioning.psm1 | `"rke"` |
| `RKE2_PROVISION_HOST_TEMPLATES` | Rke2-ProxmoxProvisioning.psm1 | none — single-entry fallback, template id `0` |
| `RKE2_PROVISION_HOST_STORAGE_POOLS` | Rke2-ProxmoxProvisioning.psm1 | `{}` (triggers auto-discovery) |
| `RKE2_PROVISION_BASE_VM_USERNAME` | Rke2-ProxmoxProvisioning.psm1 | `""` |
| `RKE2_PROVISION_BASE_VM_PASSWORD` | Rke2-ProxmoxProvisioning.psm1 | `""` (secret) |
| `RKE2_PROVISION_MIN_VM_PX_ID` | Rke2-ProxmoxProvisioning.psm1 | `"200"` |
| `RKE2_PROVISION_MAX_VM_PX_ID` | Rke2-ProxmoxProvisioning.psm1 | `"299"` |
| `RKE2_PROVISION_CLUSTER_NODE` | Rke2-ProxmoxProvisioning.psm1 | `"pxhp"` |
| `RKE2_PROVISION_CLUSTER_NODE_STORAGE` | Rke2-ProxmoxProvisioning.psm1 | `"vmthin"` |
| `IDENTITY_SERVER_URL` | Rke2-ProxmoxProvisioning.psm1 (`Test-ProductionServicesAvailable`) | none — no getter/setter at all, read directly |
| `API_CLIENT_ID` | Unifi.psm1 | none (secret) |
| `API_CLIENT_SECRET` | Unifi.psm1 | none (secret) |
| `API_USERNAME` | Unifi.psm1 | none (secret) |
| `API_PASSWORD` | Unifi.psm1 | none (secret) |
| `API_AUTH_URL` | Unifi.psm1 | none |
| `API_PROVISION_URL` | Unifi.psm1 | none |

(That's actually 19 rows / 18 unique concerns — `RKE2_PROVISION_SECRETS_FILE`
and the hardcoded path used inside `New-PxRke2ClusterNode` may be redundant;
confirm during phase 1.)

Corresponding setters (`Set-PxRke2Settings`, `Set-ProxmoxSettings`,
`Set-AuthAPIEnvironmentVariables`, `Set-UnifiEnvironmentVariables`) write to
**both** `$env:` and the persisted registry value as a side effect of being
called — configuration is mutated by running functions, not by editing a
file by hand. `Export-PxProvisioningSettings`/`Import-PxProvisioningSettings`
+ `settings/*.json` (`pmxblack.json`, `pmxblue.json`, `pxhp.json` — one per
Proxmox host profile) is the real "switch cluster" mechanism in practice,
and those files hold plaintext API tokens and VM passwords, gitignored but
otherwise unprotected.

All persistence is Windows-only (`EnvironmentVariableTarget.User`) — this
tooling cannot currently run unmodified in CI or on Linux.

## Packer template relationship

Three call sites independently build `packer build ...` command lines and
shell out via `Invoke-Expression`, each with slightly different
variable-substitution mechanics:

- `New-PxRke2ClusterNode` (Rke2-ProxmoxProvisioning.psm1) → regex
  string-replace into `templates\proxmox\rke-quick\secrets-template.pkrvars.hcl`
  → `secrets.pkrvars.hcl`, then `packer build` against `null.pkr.hcl` (a
  Packer "null" source — SSH to an already-cloned VM, no create step; the
  Proxmox clone happens separately in PowerShell). `null.pkr.hcl` still
  declares an unused `hyperv` required_plugin block, leftover from the
  pre-Proxmox codebase.
- `Build-PXUbuntuTemplate` (Proxmox-Provisioning.psm1) → arbitrary
  `-TemplateFile`, typically `templates\proxmox\ubuntu-base\*.pkr.hcl`,
  which **does** do a real `proxmox-iso`-style build against cloud-init
  `http/user-data`.
- `Copy-PXUbuntuTemplateAndProvision` (Proxmox-Provisioning.psm1) →
  arbitrary `-TemplateFile`, used for build agents via
  `Create-NewPxBuildAgent.ps1` → `templates\buildagents\null.pkr.hcl`.

Each of the three reimplements: read a `.pkrvars.hcl`, build
`-on-error=`/`-var-file`/http-args strings, check `$global:LASTEXITCODE`,
clean up the VM/Unifi client on failure.

## Documentation

- `README.md` (repo root) — stale, still titled "Provisioning Scripts -
  Hyper-V", references a deleted `HyperV-Provisioning.psm1`.
- `templates/proxmox/ubuntu-base/README.md` — documents `Build-PXUbuntuTemplate`'s
  Packer variables (`px_user`, `px_password`, `username`, `password`,
  `px_node`, `px_cluster_address`, `cpus`, `disk_size`, `files_dirs`, `http`).
- `tests/README.md` (285 lines) — Pester setup/usage, mocking conventions,
  current coverage list, troubleshooting.
- `docs/` (7 files, untracked before this refactor plan) — planning/design
  docs accumulated during the cycling-automation feature (dated late Jan –
  early Feb 2026): `rke2-cluster-cycling-automation-plan.md` (60.9 KB, the
  big one), `phase1-manual-testing-guide.md`, `rke2-version-control.md`,
  `phase2-implementation-summary.md`, `phase1-deliverables-summary.md`,
  `controlled-rolling-updates.md`, `cycling-script.md`. Significant overlap
  between them (same feature described from different phase angles) —
  candidates for consolidation in phase 4.
- No dedicated environment-variable/settings reference doc exists anywhere.

## Test coverage

- `tests/Rke2-ProxmoxProvisioning.Tests.ps1` (747 lines, ~39 tests per
  `tests/README.md`: 35 unit + 4 integration) covers the smaller pure
  functions: `Get-PodsOnNode`, `Get-PDBBlockers`, `Get-UnhealthyPods`,
  `Wait-K8NodeReady`, `Test-EtcdClusterHealth`, `Test-ClusterHealth`,
  `Get-Rke2NodeMachineName`, `Get-PxVmSettings`, `Get-ClusterVmPrefix`,
  `Test-ClusterInfo`, `Test-ClusterConnectionInfo`, plus a few
  integration-style tests for `Get-ProxmoxStorageCapacity` (skipped if
  `Corsinvest.ProxmoxVE.Api` isn't installed).
- **No tests** for `Proxmox-Wrapper.psm1`, `Proxmox-Provisioning.psm1`, or
  `Unifi.psm1` — despite `Run-Tests.ps1` configuring code coverage paths for
  all four root modules (coverage for these three reports 0%).
- **No tests** for the large orchestrators: `Invoke-Rke2ServerCycling`,
  `Invoke-Rke2AgentCycling`, `Test-ClusterReadyForCycling`,
  `Start-NodeDrainWithMonitoring`, `Remove-NodeFromPxRke2Cluster`,
  `New-PxRke2ClusterNode`, or the balancing algorithms
  (`Get-BalancedProxmoxNode`, `Get-BalancedStoragePool`). Per
  `tests/README.md`, these are covered only by manual testing
  (`docs/phase1-manual-testing-guide.md`) against a live cluster.

## Pain points summary (drives the phase breakdown)

1. Monolithic module, no export boundary, no sectioning → phase 2.
2. Env-var config scattered across 3 duplicated fallback families, one var
   with no getter, Windows-registry-only persistence → phase 1.
3. Packer invocation duplicated 3x with slightly different mechanics →
   phase 3.
4. Duplicated `Test-Imports`, relative-path imports coupling every call to
   CWD == repo root → phase 2.
5. Dead code (`Verify-IPs.ps1`) and stale docs (README Hyper-V framing) →
   phase 4.
6. Plaintext secrets in `settings/*.json` and the registry → touched in
   phase 1 (documented + isolated, not solved — seе phase 1 for scope).
7. No session/ticket reuse across `Proxmox-Wrapper.psm1` calls (every call
   re-authenticates) → noted as a stretch item in phase 2, not required.
8. Test coverage gap on 3 of 4 modules and all orchestration logic →
   phase 5.
