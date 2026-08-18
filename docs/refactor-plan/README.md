# Provisioning Scripts Refactor Plan

Status: proposed, not started. This document is the entry point; implementation
should proceed phase by phase, each phase as its own PR, ideally executed by
an agent working from the corresponding section below plus the linked detail
docs.

## Why

The repo has grown into a working but tangled set of PowerShell modules that
provision Proxmox VMs, join them to RKE2 clusters, and cycle nodes for
maintenance. It works, but:

- One file (`Rke2-ProxmoxProvisioning.psm1`, 3,266 lines) does provisioning,
  YAML config generation, settings/env management, Kubernetes health checks,
  and multi-step cycling orchestration, with no public/private boundary
  (`Export-ModuleMember` is never called, so all 31 functions — helpers
  included — are exposed) and no internal sectioning.
- Configuration lives in 18 loosely-namespaced environment variables
  (`PX_*`, `RKE2_PROVISION_*`, `API_*`, plus a bare `IDENTITY_SERVER_URL`),
  read via hand-duplicated 3-step fallback logic repeated per variable in
  three different files, and persisted only to the Windows **User**-scope
  registry — which is tedious to set up on a new machine and impossible to
  run from CI/Linux without rework.
- Three separate call sites hand-build `packer build ...` command strings
  and shell out via `Invoke-Expression`, each reimplementing "clone VM →
  render vars file → packer build → clean up on failure" slightly
  differently.
- Dead code and stale docs remain from the pre-Proxmox, Hyper-V era
  (`Verify-IPs.ps1`, `README.md`'s framing, a reference to a deleted
  `HyperV-Provisioning.psm1`).
- Automated test coverage exists only for the smaller, pure functions in one
  module; the Proxmox API wrapper, the generic provisioning module, the
  Unifi client, and all cycling/orchestration logic are untested.
- Secrets (Proxmox API tokens, VM passwords) are persisted in plaintext in
  both the Windows registry and `settings/*.json` profile files.

None of this blocks day-to-day use today, but it makes the codebase hard to
extend confidently and risky to hand off. The goal of this refactor is to
make the two real workflows — **provision/cycle RKE2 nodes** and **manage
build agents** — easier to reason about, easier to configure, and safe to
change without a live cluster to test against.

## Survey of current state

Full inventory (files, functions, env vars, template relationships, test
coverage) is in [`00-current-state.md`](00-current-state.md). Read that
first if you're picking this up cold — it's the ground truth the rest of
this plan is built on.

## Goals

1. **Modularize** `Rke2-ProxmoxProvisioning.psm1` into focused modules with
   an explicit public API (`Export-ModuleMember`), so a reader can find
   "where does node provisioning happen" vs. "where does health checking
   happen" without scanning 3,000 lines.
2. **Centralize configuration** into a single settings module: settings
   files (the existing `settings/*.json` profile idea, generalized) are the
   required source of truth, environment variables are a thin override
   layer with names mechanically derived from the settings schema
   (`PXPROV_<DOMAIN>_<NAME>`, replacing today's inconsistent `PX_*`/
   `RKE2_PROVISION_*`/`API_*` mix), and the Windows registry is dropped
   entirely — no more `EnvironmentVariableTarget.User` persistence.
3. **Unify the Packer invocation path** into one shared function so
   provisioning, cycling, and build-agent creation all go through the same
   "render vars → packer build → cleanup on failure" code.
4. **Remove dead code and fix stale docs** (`Verify-IPs.ps1`, README
   Hyper-V framing, duplicated `Test-Imports`).
5. **Raise test coverage** on the pieces that can be tested without a live
   cluster (settings loading, Packer command construction, Proxmox
   node/storage balancing algorithms, config file rendering), without
   pretending we can unit-test live API calls.
6. **Do all of this without changing external behavior** — same functions
   callable with the same names where practical, same CLI entrypoints, same
   generated files — so the refactor can land incrementally and be verified
   against the existing manual testing guide at each step.

## Non-goals

- Not migrating off Windows/PowerShell.
- Not replacing the Corsinvest Proxmox API wrapper library.
- Not building a new CI/CD pipeline (the Azure DevOps cycling pipeline in
  the sibling `ops-automation` repo is out of scope; this plan only touches
  what lives in `provisioning-projects`).
- Not redesigning the RKE2 cycling *algorithm* (add-then-remove, quorum
  checks, etc.) — only where that logic lives and how it's tested.

## Phases

Each phase is a standalone doc under this directory so it can be handed to
an implementation agent independently, with enough context to work without
re-deriving the survey. Do them in order — later phases assume earlier ones
landed — but each should be its own PR/commit, reviewed and merged before
the next starts.

| Phase | Doc | Summary |
|---|---|---|
| 1 | [`01-settings-consolidation.md`](01-settings-consolidation.md) | Replace the 3 duplicated env-var get/set families with one settings module; define a schema; keep the JSON-profile mechanism but make it the primary config path |
| 2 | [`02-module-restructure.md`](02-module-restructure.md) | Split `Rke2-ProxmoxProvisioning.psm1` into focused modules with explicit exports; fix the relative-import/CWD coupling |
| 3 | [`03-packer-invocation.md`](03-packer-invocation.md) | Extract the shared "render vars file → packer build → cleanup" pipeline used by node provisioning, cycling, and build-agent creation |
| 4 | [`04-cleanup-and-docs.md`](04-cleanup-and-docs.md) | Remove dead code, rewrite the root README, consolidate the 7 planning docs already in `docs/` into one architecture reference |
| 5 | [`05-test-coverage.md`](05-test-coverage.md) | Add Pester coverage for everything made testable by phases 1–3 |

## Suggested working model

Each phase doc is written so a Sonnet agent can execute it with:
- the phase doc itself,
- [`00-current-state.md`](00-current-state.md) for ground truth on what
  exists today,
- read access to the repo.

Have the agent open a plan (or just implement directly, if the phase doc's
steps are unambiguous), make the change, run `Run-Tests.ps1 -TestType Unit`,
and update the relevant section of `tests/README.md` if test files moved.
Do **not** run integration tests or anything touching a live Proxmox
cluster/Unifi API as part of an automated phase — those require the manual
testing guide (`docs/phase1-manual-testing-guide.md`) and a human running
them against real infrastructure.
