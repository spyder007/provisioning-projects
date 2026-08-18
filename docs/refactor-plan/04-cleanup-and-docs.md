# Phase 4: Cleanup and Documentation

## Goal

Remove dead code, fix stale docs, and consolidate the 7 overlapping
planning documents already in `docs/` into one coherent architecture
reference. Lower risk than phases 1–3 — mostly deletions and doc-writing —
so it can happen any time after phase 3, but doing it last means the
architecture doc can describe the *final* module layout rather than the
pre-refactor one.

## Dead code removal

- **`Verify-IPs.ps1`** — references `get-vm -ComputerName hyperv03`
  (Hyper-V), which per commit `b8fc850 Remove HyperV provisioning modules`
  no longer has supporting infrastructure in this repo. Confirm it's
  genuinely unused (grep for any script/pipeline that invokes it) before
  deleting — if the underlying "verify VM MAC/IP against Unifi records"
  check is still wanted, it should be reimplemented against Proxmox VMs,
  not removed silently. Default assumption: delete it; only rewrite if the
  user confirms the check is still needed.

## README rewrite

`README.md` is currently titled "Provisioning Scripts - Hyper-V" and
references a deleted `HyperV-Provisioning.psm1`. Rewrite it to reflect
current (post-refactor) reality:

- Title and framing: Proxmox-based provisioning for RKE2 nodes and build
  agents (not Hyper-V).
- Module list: the new module set from
  [phase 2](02-module-restructure.md) (`Rke2-Provisioning.psm1`,
  `Rke2-Config.psm1`, `Rke2-Cluster.psm1`, `Rke2-Health.psm1`,
  `Rke2-Drain.psm1`, `Rke2-Cycling.psm1`, `Settings.psm1`,
  `Proxmox-Wrapper.psm1`, `Proxmox-Provisioning.psm1`, `Unifi.psm1`), each
  with a one-line description and a pointer to its exported functions
  (`Get-Help <function> -Full` remains the detailed reference — keep
  encouraging that, per the existing README's convention).
- Configuration: point to `docs/settings-reference.md` (from phase 1)
  instead of documenting env vars inline.
- Keep what's still accurate: Packer/OpenSSL prerequisites, the Packer HTTP
  firewall rule note, the `authorized_keys` requirement, git submodule
  setup for build agents, `.pkrvars.hcl` convention.
- Remove: any remaining Hyper-V references, the dead
  `HyperV-Provisioning.psm1` mention.

## Consolidating `docs/`

The 7 existing files under `docs/` (all dated late Jan – early Feb 2026)
describe the RKE2 cycling automation feature from overlapping angles:
`rke2-cluster-cycling-automation-plan.md` (60.9 KB — the master plan),
`phase1-manual-testing-guide.md`, `rke2-version-control.md`,
`phase2-implementation-summary.md`, `phase1-deliverables-summary.md`,
`controlled-rolling-updates.md`, `cycling-script.md`.

Do not delete these outright — they're a real record of design decisions
(e.g. `controlled-rolling-updates.md` explains *why* the naive
cycle-everything-older-than-N-days approach was rejected, which is
load-bearing context, not noise). Instead:

1. Create `docs/architecture.md` — a fresh, current-state reference
   covering: the two workflows (RKE2 node lifecycle, build agent
   lifecycle), the module map from phase 2, the settings model from
   phase 1, the Packer invocation path from phase 3, and a short "how
   cycling works" summary that links out to the detailed design docs
   rather than re-explaining them.
2. Add a one-paragraph header to each of the 7 existing docs noting it's a
   point-in-time design/planning document (not a living reference) and
   linking to `docs/architecture.md` for current state. Do not rewrite
   their content — they're historical record.
3. `phase1-manual-testing-guide.md` is the exception: keep it as the active
   manual testing reference (it's linked from this refactor plan's phase
   docs as the thing a human runs after each phase), just fix any function
   names/paths in it that changed during phases 1–3.
4. Move `tests/README.md`'s content pointer: if `docs/architecture.md` now
   describes the module layout, make sure `tests/README.md` doesn't
   duplicate that description — it should stay focused on how to run and
   write tests.

## Steps

1. Confirm `Verify-IPs.ps1` has no callers; delete it (or reimplement
   against Proxmox if the user says the check is still wanted — ask rather
   than assume).
2. Rewrite `README.md`.
3. Write `docs/architecture.md`.
4. Add the point-in-time header to the 6 non-testing-guide docs.
5. Update `phase1-manual-testing-guide.md` for any renamed functions/paths
   from phases 1–3.
6. Trim any module-layout duplication out of `tests/README.md`.

## Acceptance criteria

- No remaining Hyper-V references anywhere in first-party docs/scripts
  (submodule content under `templates/buildagents/lib/virtual-environments`
  is out of scope).
- `README.md` accurately describes the current module set and points to
  `docs/settings-reference.md` and `docs/architecture.md`.
- `docs/architecture.md` exists and is the single "start here" doc for
  understanding the system as it exists after this refactor.
- `phase1-manual-testing-guide.md` still executes correctly against the
  post-refactor function names/paths.
