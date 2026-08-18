# Phase 2: Module Restructure

## Goal

Split `Rke2-ProxmoxProvisioning.psm1` (3,266 lines, 31 implicitly-public
functions, no internal sectioning) into focused modules with explicit
public/private boundaries, and fix the CWD-coupled relative-path imports.

Depends on [phase 1](01-settings-consolidation.md) landing first — the
settings functions this phase moves are simpler to relocate once they're
thin wrappers over `Settings.psm1` rather than containing their own inline
logic.

## Why split it this way

The function inventory in
[`00-current-state.md`](00-current-state.md#rke2-proxmoxprovisioningpsm1-3266-lines--function-inventory)
already clusters cleanly by responsibility even though the file doesn't
reflect that today. Group by what a reader would search for, not by
implementation detail:

| New module | Functions (from current file) | Responsibility |
|---|---|---|
| `Rke2-Provisioning.psm1` | `Add-PxNodeToRke2Cluster`, `New-PxRke2ClusterNode`, `Remove-NodeFromPxRke2Cluster`, `Get-Rke2NodeMachineName`, `Get-ClusterVmPrefix`, `Get-PxVmSettings` | Creating/removing individual nodes |
| `Rke2-Config.psm1` | `New-Rke2AgentConfig`, `New-Rke2ServerConfig` | Rendering YAML config for a node |
| `Rke2-Cluster.psm1` | `Get-ClusterInfo`, `Get-ClusterNodeInfo`, `Get-Rke2AgedNodes`, `Get-Rke2NodesToCycle`, `Test-ClusterConnectionInfo`, `Test-ClusterInfo`, `Invoke-K8Command`, `Invoke-K8CommandJson` | Reading cluster/node state, low-level kubectl wrappers |
| `Rke2-Health.psm1` | `Wait-K8NodeReady`, `Wait-AllAgentsReady`, `Get-UnhealthyPods`, `Test-ClusterHealth`, `Test-EtcdClusterHealth`, `Get-ProxmoxStorageCapacity`, `Test-ProxmoxStorageCapacity`, `Get-ClusterCapacity`, `Test-ProductionServicesAvailable` | Health/capacity checks |
| `Rke2-Drain.psm1` | `Get-PodsOnNode`, `Get-PDBBlockers`, `Start-NodeDrainWithMonitoring`, `Get-DrainBlockersDiagnostics` | Drain mechanics and diagnostics |
| `Rke2-Cycling.psm1` | `Invoke-Rke2ServerCycling`, `Invoke-Rke2AgentCycling`, `Test-ClusterReadyForCycling`, `Get-ClusterCyclingStatus` | Top-level cycling orchestration (the biggest, most stateful functions — keep them together since they call each other heavily) |
| `Settings.psm1` (from phase 1) | `Get-PxRke2Settings`, `Set-PxRke2Settings`, `Export-PxProvisioningSettings`, `Import-PxProvisioningSettings` | already relocated in phase 1 |

Do not try to make this split perfectly non-overlapping on the first pass —
`Rke2-Cycling.psm1` will need to import `Rke2-Health.psm1`,
`Rke2-Drain.psm1`, and `Rke2-Cluster.psm1`. That's fine; make the
dependency explicit via `Import-Module` at the top of the file (see below)
rather than the current pattern of calling a `Test-Imports` helper deep
inside individual functions.

Rename the umbrella concept: keep a thin `Rke2-ProxmoxProvisioning.psd1`
module manifest (or a small `.psm1` that just re-exports) if you want
`Import-Module Rke2-ProxmoxProvisioning` to keep working as a single
entrypoint for backward compatibility with existing scripts/pipelines that
import it by that name — check `Run-Tests.ps1`, the ADO pipeline templates
referenced in `docs/phase2-implementation-summary.md`, and anything else in
this repo or the sibling `ops-automation` repo (mentioned in the docs but
out of scope to edit) that imports it by name before deciding whether this
compatibility shim is worth keeping.

## Fixing the import coupling

Today, `Test-Imports` (duplicated, once in `Rke2-ProxmoxProvisioning.psm1`
and once in `Proxmox-Provisioning.psm1`) force re-imports sibling modules
via relative path `./ModuleName.psm1`, called from inside individual public
functions — meaning correctness depends on the caller's current working
directory being the repo root.

Replace with:

- Each new module's top-level `Import-Module` statements use
  `$PSScriptRoot`-relative paths (`Import-Module (Join-Path $PSScriptRoot
  'Settings.psm1')`), resolved once at module-load time, not per function
  call.
- Delete both copies of `Test-Imports` once nothing calls it.
- Verify this actually removes the CWD dependency by running a test/script
  from a directory other than the repo root and confirming imports still
  resolve (a quick manual smoke check, not necessarily a Pester test).

## Export boundaries

Add explicit `Export-ModuleMember -Function @(...)` to every new module,
listing only the functions meant to be called from outside (e.g.
`Rke2-Cycling.psm1` exports `Invoke-Rke2ServerCycling`,
`Invoke-Rke2AgentCycling`, `Test-ClusterReadyForCycling`,
`Get-ClusterCyclingStatus`, but not any private helpers introduced along
the way). This is also the point to decide, module by module, whether any
of the 31 current functions were actually meant to be private helpers
(e.g. `Get-Rke2NodeMachineName` is arguably an implementation detail of
`New-PxRke2ClusterNode`, not something a caller should invoke directly) —
if so, keep them unexported but leave the exported surface behaviorally
identical to today for anything currently used by consumers (grep
`Create-NewPxBuildAgent.ps1`, `Delete-OldBuildAgents.ps1`,
`Disable-OldBuildAgents.ps1`, and the test file for actual external call
sites before narrowing any export list).

## Also fix while touching this file

- `Proxmox-Provisioning.psm1`'s copy of `Test-Imports` — same fix, or
  delete it if `Proxmox-Provisioning.psm1` itself gets a
  `$PSScriptRoot`-relative import at load time instead.

## Steps

1. Confirm phase 1 is merged (settings functions already relocated).
2. Grep every call site (this repo only) of every function in the
   inventory table to build a "who calls what" map — this determines the
   export lists and confirms nothing outside the module tree reaches into
   an internal helper directly.
3. Create the six new `.psm1` files, moving functions per the table above,
   each with `$PSScriptRoot`-relative imports of its dependencies and an
   explicit `Export-ModuleMember`.
4. Decide on and implement (or explicitly skip, with a note in this doc's
   "Decisions" section once done) the `Rke2-ProxmoxProvisioning.psd1`
   backward-compatible umbrella manifest.
5. Delete `Rke2-ProxmoxProvisioning.psm1` and both copies of `Test-Imports`.
6. Update `tests/Rke2-ProxmoxProvisioning.Tests.ps1` imports (and consider
   splitting the test file to mirror the new module boundaries — see
   [phase 5](05-test-coverage.md), but a straight import-path fix is enough
   for this phase to not break existing tests).
7. Update `Run-Tests.ps1`'s code-coverage path list to include all new
   module files instead of the old single file.
8. Run `Run-Tests.ps1 -TestType Unit` and confirm all existing tests still
   pass.
9. Smoke-test module loading from a non-repo-root working directory.

## Acceptance criteria

- No file over ~700 lines in the new module set (roughly the size of the
  largest already-reasonable file, `Proxmox-Wrapper.psm1`, as a ceiling).
- Every module has an explicit `Export-ModuleMember`.
- No relative `./` imports remain; all use `$PSScriptRoot`.
- Both copies of `Test-Imports` are gone.
- Existing unit tests pass with only import-path changes, no behavior
  changes.
- Module loading works regardless of caller's CWD (spot-checked manually).
