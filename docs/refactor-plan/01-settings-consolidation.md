# Phase 1: Settings Consolidation

## Goal

Replace the three duplicated env-var get/set families (in
`Rke2-ProxmoxProvisioning.psm1`, `Proxmox-Wrapper.psm1`, `Unifi.psm1`) with
one shared settings mechanism: **settings files are the source of truth,
environment variables are an explicit override layer, and the Windows
registry is dropped entirely.**

Read [`00-current-state.md`](00-current-state.md) first — the "Environment
variable configuration" section lists all 18 current variables and where
they're read.

## Decision (superseding earlier drafts of this doc)

Two things settled after discussion, both binding for this phase:

1. **No registry persistence, at all.** `[System.Environment]::SetEnvironmentVariable(...,
   [EnvironmentVariableTarget]::User)` goes away completely — not
   opt-in-via-flag, gone. Settings live in a JSON file
   (the existing `settings/*.json` profile mechanism, generalized) and
   nowhere else on disk. This is what actually fixes the
   Windows-desktop-only portability problem, not just the duplicated
   fallback logic.
2. **Environment variables stay, but only as an override layer with names
   that deterministically correlate to the settings-file keys.** Today's
   names (`PX_HOSTS_AND_PORTS`, `RKE2_PROVISION_BASE_VM_PASSWORD`,
   `API_CLIENT_SECRET`, ...) don't share a prefix or structure, so there's
   no way to look at a settings-file key and guess its env var name or vice
   versa. Fix that as part of this phase — see naming scheme below.

## Why this order

Everything else in the plan (module split, Packer unification, tests)
touches functions that call into settings. Doing this first means later
phases work against one stable settings API instead of three.

## Design

### 1. A settings schema

Create `Settings.psd1` (or `.psm1` with a data section) at repo root — a
single declarative table listing every setting: name, owning "domain"
(`Proxmox`, `Rke2`, `Unifi`), default value (or `$null` if required),
whether it's a secret (for masking in `Get-*` output / logging), and a
one-line description. This becomes the source of truth — the current
scattered inline defaults in `Get-PxRke2SettingsFromEnvironment`,
`Get-ProxmoxSettings`, `Get-AuthApiEnvironmentVariables`/
`Get-UnifiEnvironmentVariables` all get merged into it.

Use this pass to resolve the one open question flagged in the survey:
whether `RKE2_PROVISION_SECRETS_FILE` is actually used anywhere distinct
from the hardcoded `templates\proxmox\rke-quick\secrets.pkrvars.hcl` path
in `New-PxRke2ClusterNode` — grep for its usage and either wire it in
properly or drop it from the schema.

Also give `IDENTITY_SERVER_URL` a proper schema entry — it's currently read
directly with no getter/setter, the only variable of the 18 without one.

### 2. Env var naming scheme, derived from the schema

Every schema entry gets a `Domain` (`Proxmox`, `Rke2`, `Unifi`) and a
`Name` (camelCase, matches its key in the settings JSON file, e.g.
`apiToken`, `nodePrefix`, `clientSecret`). The override env var name is
**mechanically derived, never hand-picked**: `PXPROV_<DOMAIN>_<NAME>` in
SCREAMING_SNAKE_CASE — e.g. settings-file key `proxmox.apiToken` ⇔ env var
`PXPROV_PROXMOX_API_TOKEN`; `unifi.clientSecret` ⇔ `PXPROV_UNIFI_CLIENT_SECRET`;
`rke2.nodePrefix` ⇔ `PXPROV_RKE2_NODE_PREFIX`. One prefix (`PXPROV_`) across
the whole project, replacing today's inconsistent mix of `PX_*`,
`RKE2_PROVISION_*`, and bare `API_*`. Because the derivation is mechanical,
`Settings.psm1` can compute the expected env var name from the schema
entry itself — no second hand-maintained mapping table to drift out of
sync.

Proposed full rename table (old → new schema key → derived env var):

| Old variable | New settings key | New env var override |
|---|---|---|
| `PX_HOSTS_AND_PORTS` | `proxmox.hostsAndPorts` | `PXPROV_PROXMOX_HOSTS_AND_PORTS` |
| `PX_API_TOKEN` | `proxmox.apiToken` | `PXPROV_PROXMOX_API_TOKEN` |
| `RKE2_PROVISION_CLUSTER_STORAGE` | `rke2.clusterStorage` | `PXPROV_RKE2_CLUSTER_STORAGE` |
| `RKE2_PROVISION_SECRETS_FILE` | *(resolve usage first — drop or keep as `rke2.secretsFile`)* | `PXPROV_RKE2_SECRETS_FILE` |
| `RKE2_PROVISION_NODE_PREFIX` | `rke2.nodePrefix` | `PXPROV_RKE2_NODE_PREFIX` |
| `RKE2_PROVISION_HOST_TEMPLATES` | `rke2.hostTemplates` | `PXPROV_RKE2_HOST_TEMPLATES` |
| `RKE2_PROVISION_HOST_STORAGE_POOLS` | `rke2.hostStoragePools` | `PXPROV_RKE2_HOST_STORAGE_POOLS` |
| `RKE2_PROVISION_BASE_VM_USERNAME` | `rke2.baseVmUsername` | `PXPROV_RKE2_BASE_VM_USERNAME` |
| `RKE2_PROVISION_BASE_VM_PASSWORD` | `rke2.baseVmPassword` | `PXPROV_RKE2_BASE_VM_PASSWORD` |
| `RKE2_PROVISION_MIN_VM_PX_ID` | `rke2.minVmId` | `PXPROV_RKE2_MIN_VM_ID` |
| `RKE2_PROVISION_MAX_VM_PX_ID` | `rke2.maxVmId` | `PXPROV_RKE2_MAX_VM_ID` |
| `RKE2_PROVISION_CLUSTER_NODE` | `rke2.clusterNode` | `PXPROV_RKE2_CLUSTER_NODE` |
| `RKE2_PROVISION_CLUSTER_NODE_STORAGE` | `rke2.clusterNodeStorage` | `PXPROV_RKE2_CLUSTER_NODE_STORAGE` |
| `IDENTITY_SERVER_URL` | `rke2.identityServerUrl` | `PXPROV_RKE2_IDENTITY_SERVER_URL` |
| `API_CLIENT_ID` | `unifi.clientId` | `PXPROV_UNIFI_CLIENT_ID` |
| `API_CLIENT_SECRET` | `unifi.clientSecret` | `PXPROV_UNIFI_CLIENT_SECRET` |
| `API_USERNAME` | `unifi.username` | `PXPROV_UNIFI_USERNAME` |
| `API_PASSWORD` | `unifi.password` | `PXPROV_UNIFI_PASSWORD` |
| `API_AUTH_URL` | `unifi.authUrl` | `PXPROV_UNIFI_AUTH_URL` |
| `API_PROVISION_URL` | `unifi.provisionUrl` | `PXPROV_UNIFI_PROVISION_URL` |

This is a breaking rename — anything that currently sets the old env var
names (a human's shell profile, an ADO pipeline, a scheduled task) stops
working silently unless updated. Call this out loudly in the PR and in
`docs/settings-reference.md`; it's the one part of this phase that needs a
human to update out-of-repo state (pipeline variable definitions, etc.)
alongside the code change.

### 3. One generic get/set implementation

A single `Settings.psm1` module (new) with:

- `Get-PxSetting -Name <string>` — looks up the schema entry, resolves
  `PXPROV_<DOMAIN>_<NAME>` from `$env:` if set, otherwise falls back to the
  value from the loaded settings file, otherwise the schema default (or
  `$null`/throw if required and unset). Two-step fallback, not three — no
  registry involved anywhere.
- `Set-PxSetting -Name <string> -Value <string>` — sets the in-memory
  settings object (`$Script:PxSettings`) for the current session only.
  Does not touch `$env:` or any persistent store. Persisting a change means
  writing it into a settings file and re-importing (see below) — there is
  no other write path.
- Keep the existing domain-facing function names as thin wrappers so
  callers don't change: `Get-ProxmoxSettings`, `Get-PxRke2Settings`,
  `Get-AuthApiEnvironmentVariables`, `Get-UnifiEnvironmentVariables`, and
  their `Set-*` counterparts, each delegating to `Get-PxSetting`/
  `Set-PxSetting` instead of hand-written per-variable fallback code.

### 4. Settings files are required, with a default-generator function

Generalize the existing `settings/*.json` profile mechanism
(`pmxblack.json`, `pmxblue.json`, `pxhp.json`) into the **only** persistent
config store:

- `New-PxDefaultSettings [-Path <file>]` — new function. Returns (and
  optionally writes to disk) a fully-populated settings object built from
  the schema's defaults, with secrets left blank/placeholder. This is what
  someone runs once on a new workstation or when standing up a new profile
  — `New-PxDefaultSettings -Path settings/newhost.json`, then hand-edit the
  blanks.
- `Import-PxProvisioningSettings -Path <file>` — loads a settings file into
  `$Script:PxSettings` for the session. This becomes the **required** first
  step of using any of these modules interactively; there is no more
  "it just works from ambient env vars/registry" fallback path. Fail fast
  with a clear error if no settings have been imported and a required
  value is requested.
- `Export-PxProvisioningSettings -Path <file>` — writes the current
  in-memory settings back out (e.g. after `Set-PxSetting` calls during a
  session), same as today.
- `PXPROV_*` env vars, when set, override the imported file's values for
  that process only — they never get written back into the file. This is
  the mechanism CI/pipelines use to inject secrets without a file on disk:
  import a checked-in non-secret defaults file, then supply
  `PXPROV_PROXMOX_API_TOKEN` etc. as pipeline variables.
- Leave the plaintext-secrets-in-a-JSON-file situation as-is functionally
  for local/interactive use (not solving secret storage in this refactor),
  but document it as a known risk in `docs/settings-reference.md`, and
  note that CI should prefer the env-var override path specifically to
  avoid putting secrets in a file at all.

### 5. Documentation

Write `docs/settings-reference.md`: the full rename table above, a table of
every setting (settings-file key, derived env var, default, secret y/n,
description) generated from the schema, and a short "how to configure a new
workstation" walkthrough:
`New-PxDefaultSettings -Path settings/myhost.json` → hand-edit secrets →
`Import-PxProvisioningSettings -Path settings/myhost.json` → optionally
override individual values per-process with `PXPROV_*` env vars. Call out
explicitly that the registry is no longer used and any old User-scope
env vars set by a previous version of these scripts are now inert and can
be cleaned up (`[Environment]::SetEnvironmentVariable('OLD_NAME', $null,
'User')`).

## Steps

1. Grep all three files for every `$env:` read/write and the two
   `[System.Environment]::*EnvironmentVariable` call patterns to build the
   complete variable list (cross-check against the 18 in
   `00-current-state.md`, since that list was built the same way but a
   second pass catches anything missed).
2. Write `Settings.psd1` with the full schema (domain, name, default,
   secret flag, description — the derived `PXPROV_<DOMAIN>_<NAME>` env var
   name is computed from domain+name, not stored separately).
3. Write `Settings.psm1` with `Get-PxSetting`/`Set-PxSetting`,
   `New-PxDefaultSettings`, and file-backed `Import-`/`Export-PxProvisioningSettings`.
4. Rewrite `Get-ProxmoxSettings`/`Set-ProxmoxSettings` (Proxmox-Wrapper.psm1),
   `Get-PxRke2SettingsFromEnvironment`/`Set-PxRke2Settings`
   (Rke2-ProxmoxProvisioning.psm1), and the Unifi equivalents to delegate to
   `Settings.psm1`, preserving their existing signatures and return shapes.
5. Wire `IDENTITY_SERVER_URL` into the schema and give it a real getter,
   update `Test-ProductionServicesAvailable` to use it.
6. Resolve the `RKE2_PROVISION_SECRETS_FILE` question (use it or remove it).
7. Delete every `[System.Environment]::*EnvironmentVariable(..., 'User')`
   call in the codebase — grep to confirm none remain.
8. Regenerate `settings/pmxblack.json`, `settings/pmxblue.json`,
   `settings/pxhp.json` (gitignored, so this is a local step, not a commit)
   under the new key names using `New-PxDefaultSettings` plus the old
   values, so existing profiles keep working after the rename.
9. Write `docs/settings-reference.md`.
10. Run `Run-Tests.ps1 -TestType Unit` — update any test that mocked the
    old fallback logic or old env var names directly.
11. Manually verify against `docs/phase1-manual-testing-guide.md`'s
    "environment variable setup" section, updated for the new names (this
    requires a human with access to real settings — flag it rather than
    attempting it as an agent).

## Acceptance criteria

- All settings resolvable through `Get-PxSetting`, with one schema file as
  the source of truth for keys/defaults/descriptions, and every env var
  override name mechanically derivable as `PXPROV_<DOMAIN>_<NAME>`.
- No function outside `Settings.psm1` contains inline fallback logic.
- No code path reads or writes `[EnvironmentVariableTarget]::User` — grep
  for `SetEnvironmentVariable`/`GetEnvironmentVariable` returns zero hits
  outside historical docs.
- A settings file is required to use any of these modules; there is no
  ambient-env-var-only mode of operation left.
- `New-PxDefaultSettings` produces a valid, fully-keyed settings file from
  schema defaults alone.
- `docs/settings-reference.md` exists, lists the full old→new rename table,
  and lists every setting with its derived env var override name.
- Existing unit tests pass (with mock/name updates where the rename
  touched them, not behavior changes beyond the rename itself).
