# Phase 3: Unify Packer Invocation

## Goal

Replace the three independent "clone/render vars → `packer build` →
cleanup on failure" implementations with one shared function.

Depends on [phase 2](02-module-restructure.md) landing first, since the
call site inside RKE2 provisioning will live in the new
`Rke2-Provisioning.psm1`.

## Current duplication

Per [`00-current-state.md`](00-current-state.md#packer-template-relationship),
three call sites each hand-build a `packer build ...` string and run it via
`Invoke-Expression`:

1. `New-PxRke2ClusterNode` — regex string-replace into
   `secrets-template.pkrvars.hcl` → `secrets.pkrvars.hcl`, build against
   `templates\proxmox\rke-quick\null.pkr.hcl`.
2. `Build-PXUbuntuTemplate` (`Proxmox-Provisioning.psm1`) — arbitrary
   `-TemplateFile`, typically an actual `proxmox-iso` build.
3. `Copy-PXUbuntuTemplateAndProvision` (`Proxmox-Provisioning.psm1`) —
   arbitrary `-TemplateFile`, used for build agents.

Each independently: reads/writes a `.pkrvars.hcl` file, builds
`-on-error=`/`-var-file=`/http-args strings, checks
`$global:LASTEXITCODE`, and cleans up the VM/Unifi client on failure — with
different variable-substitution mechanics (regex-replace into a template
file vs. `Get-Content -replace` on `user-data`).

## Design

New function in `Proxmox-Provisioning.psm1` (this module is already the
"generic Proxmox+Packer" one, so this belongs there rather than in a new
file):

```
Invoke-PxPackerBuild
    -TemplateFile <path to .pkr.hcl>
    -VarsFile <path to .pkrvars.hcl>          # already-rendered, caller's job to produce
    [-OnErrorAction <string>]                  # maps to packer's -on-error=
    [-ExtraArgs <string[]>]                    # anything not covered above
    -OnFailure <scriptblock>                   # cleanup callback (delete VM, delete Unifi client, etc.)
```

This function owns: constructing the packer CLI arguments, invoking
`packer init` + `packer build` (prefer `Start-Process`/the call operator
`&` with an argument array over `Invoke-Expression` — this also closes a
minor shell-injection-shaped risk from string-building CLI args out of
values that may include VM names/IPs sourced from Unifi/settings), checking
the exit code, and invoking `-OnFailure` if it's non-zero. It does **not**
own rendering the vars file — that stays call-site-specific since the three
callers render vars differently (RKE2's regex-template-replace vs. the
Ubuntu-base `user-data` replace), and forcing one rendering strategy onto
all three would be a bigger, riskier change than this phase needs.

Each of the three current implementations is rewritten to: render its own
vars file as it does today, then call `Invoke-PxPackerBuild` with an
`-OnFailure` scriptblock that does whatever cleanup that call site already
does (VM delete, Unifi client delete, or nothing).

## Also worth doing while here

- `templates\proxmox\rke-quick\null.pkr.hcl` declares an unused `hyperv`
  required_plugin block (leftover from the pre-Proxmox codebase, noted in
  the survey) — remove it since this phase is already touching the
  surrounding invocation code and it's a one-line, zero-risk deletion.
  Confirm with `packer validate` after removing.

## Steps

1. Read all three current call sites in full (`New-PxRke2ClusterNode` in
   the new `Rke2-Provisioning.psm1`, `Build-PXUbuntuTemplate` and
   `Copy-PXUbuntuTemplateAndProvision` in `Proxmox-Provisioning.psm1`) and
   list every distinct CLI flag/argument each currently passes to `packer`,
   to make sure `Invoke-PxPackerBuild`'s parameter surface covers all of
   them without silently dropping a flag one caller relies on.
2. Implement `Invoke-PxPackerBuild` in `Proxmox-Provisioning.psm1`,
   exported.
3. Rewrite the three call sites to use it.
4. Remove the unused `hyperv` plugin block from `null.pkr.hcl`; run
   `packer validate templates\proxmox\rke-quick\null.pkr.hcl`.
5. Run `Run-Tests.ps1 -TestType Unit`.
6. Flag for manual/integration verification (this phase changes how VMs
   actually get built — do not consider it done without a human running at
   least one real provisioning flow end to end against a test VM, per
   `docs/phase1-manual-testing-guide.md`).

## Acceptance criteria

- One shared function performs the packer invocation + failure cleanup
  pattern; no remaining `Invoke-Expression "packer ..."` string-building at
  any of the three call sites.
- No CLI flag currently passed by any of the three callers is dropped.
- `null.pkr.hcl` no longer declares the unused `hyperv` plugin.
- A human has verified at least one real node-provisioning run end to end
  post-change (this cannot be verified by an agent alone).
