# Phase 5: Test Coverage

## Goal

Extend Pester coverage to the modules and functions that are currently
untested but became testable (without a live cluster) as a result of
phases 1–3, and split the monolithic test file to mirror the new module
boundaries.

Depends on phases 1–3. Should follow phase 4 or run alongside it — order
between 4 and 5 doesn't matter much, but both should follow 1–3.

## What's untested today

Per [`00-current-state.md`](00-current-state.md#test-coverage):

- `Proxmox-Wrapper.psm1` — 0% coverage.
- `Proxmox-Provisioning.psm1` — 0% coverage.
- `Unifi.psm1` — 0% coverage.
- All cycling/orchestration logic (`Invoke-Rke2ServerCycling`,
  `Invoke-Rke2AgentCycling`, `Test-ClusterReadyForCycling`,
  `Start-NodeDrainWithMonitoring`, `Remove-NodeFromPxRke2Cluster`,
  `New-PxRke2ClusterNode`) — untested, and per `tests/README.md`, covered
  only by the manual guide.

## What to target, and what not to

Be honest about what unit tests can and can't verify here. These are
infrastructure-provisioning functions whose real behavior depends on a live
Proxmox API, a live Kubernetes cluster, and a live Unifi API — a unit test
suite cannot validate "does this actually provision a working node." What
it *can* validate, with mocks, is: given a certain state, does the function
make the calls it should, handle errors the way it should, and compute the
values it should. That's the bar for this phase — don't write tests that
pretend to be integration tests by mocking so heavily they just re-assert
the mock's return value.

**Good targets (pure logic or clearly mockable I/O boundaries):**

- `Settings.psm1` (`Get-PxSetting`/`Set-PxSetting` from phase 1) — the
  3-step fallback logic is pure and easy to test exhaustively: process env
  set, registry set, neither set (default), both set (process wins), etc.
- `Invoke-PxPackerBuild` (phase 3) — mock `Start-Process`/the packer call
  and assert the constructed argument list is correct for various
  parameter combinations, and that `-OnFailure` fires on non-zero exit and
  not on success.
- Proxmox node/storage balancing algorithms in `Proxmox-Wrapper.psm1`
  (`Get-BalancedProxmoxNode`, `Get-BalancedStoragePool`) — pure functions
  given a set of node/storage stats; mock the underlying `Get-PveNodes*`
  calls and assert the balancing decision.
- Config rendering (`New-Rke2AgentConfig`, `New-Rke2ServerConfig`) — assert
  the rendered YAML matches expected structure for given inputs; these
  already exist as functions but aren't in the current test file's list per
  the survey — confirm before assuming they're untested.
- `Get-Rke2NodeMachineName`, `Get-ClusterVmPrefix`, `Get-PxVmSettings` —
  already tested; keep as-is, just relocate per the new module layout.

**Skip or keep light (would just be mock-echo tests):**

- The top-level orchestrators (`Invoke-Rke2ServerCycling`,
  `Invoke-Rke2AgentCycling`, `New-PxRke2ClusterNode`) — these are mostly
  sequencing live API calls. A full mock of every dependency to unit-test
  the sequencing is high-effort and brittle (breaks on every internal
  refactor) for low signal. If attempted, keep it to a small number of
  "does it call things in the right order and stop on failure" tests, not
  exhaustive coverage — and treat the manual testing guide as the real
  safety net for these regardless.
- `Unifi.psm1`'s actual HTTP calls — mock `Invoke-RestMethod` at the
  boundary and test `Invoke-UnifiApiWithRetry`'s retry/backoff logic and
  `Get-AuthToken`'s token-caching behavior; don't try to test against a
  real Unifi instance.

## Test file structure

Split `tests/Rke2-ProxmoxProvisioning.Tests.ps1` (747 lines) to mirror the
phase-2 module boundaries: `tests/Rke2-Provisioning.Tests.ps1`,
`tests/Rke2-Cluster.Tests.ps1`, `tests/Rke2-Health.Tests.ps1`,
`tests/Rke2-Drain.Tests.ps1`, `tests/Rke2-Cycling.Tests.ps1`, plus new
`tests/Settings.Tests.ps1`, `tests/Proxmox-Wrapper.Tests.ps1`,
`tests/Proxmox-Provisioning.Tests.ps1`, `tests/Unifi.Tests.ps1`. Update
`Run-Tests.ps1`'s discovery pattern/code-coverage paths accordingly
(it currently hardcodes coverage against the 4 root `.psm1` files — update
to the new module list from phase 2).

## Steps

1. Confirm phases 1–3 are merged.
2. Split the existing test file along module boundaries; run
   `Run-Tests.ps1 -TestType Unit` to confirm the split alone didn't break
   anything before adding new tests.
3. Add `tests/Settings.Tests.ps1` covering the fallback logic exhaustively.
4. Add tests for `Invoke-PxPackerBuild`'s argument construction and
   failure-callback behavior.
5. Add tests for the Proxmox balancing algorithms.
6. Add tests for config rendering functions (confirm current coverage
   first).
7. Add light retry/token-caching tests for `Unifi.psm1`.
8. Update `Run-Tests.ps1` coverage paths and `tests/README.md`'s coverage
   list.
9. Run full `Run-Tests.ps1 -TestType Unit` and confirm green.

## Acceptance criteria

- `Settings.psm1`, `Invoke-PxPackerBuild`, and the Proxmox balancing
  algorithms have unit test coverage.
- Test files are organized 1:1 with the phase-2 module layout.
- `Run-Tests.ps1` and `tests/README.md` accurately reflect what's covered
  and what isn't (explicitly note orchestration functions as
  manual-test-only, don't leave that gap implicit).
- No new test relies on a live Proxmox/Kubernetes/Unifi endpoint (those
  stay marked as integration tests, skipped by default, per the existing
  convention in the test file).
