---
name: dev-profile-bootstrap
description: >
  Verifies and installs the pre-elementary tool chain (App Installer/winget,
  PowerShell 7, Git, GitHub CLI, Copilot CLI) that everything else depends on,
  and validates all other profile stages without downloading. Use when the
  user wants a fresh-machine / sandbox test, reports a missing winget or
  pwsh, or asks to verify dev-profile.ps1 from zero. This is the Windows
  Developer Config profile for this PC (terminal-only, Starship, no IDEs).
---

# Dev-Profile Bootstrap & Verification

`dev-profile.ps1` at the repo root is the single entry point for this PC.
It has 6 stages: `bootstrap` (pre-elementary), `workstation` (terminal-dev),
`wsl-comfort`, languages, `sql-terminal`, AI (pytorch CUDA, llama.cpp, foundry).

## Rules (never violate)

1. **Only the bootstrap stage installs for real in verification mode.**
   `-PlanOnly` installs App Installer + pwsh + git + gh + copilot, then
   validates every other stage cheaply: engine workload definitions load,
   `irm` shims are fetched (not invoked), AI scenarios run with `-PlanOnly`.
   No language/AI downloads.
2. **Reuse host tools** (`Test-HostTool` in `dev-profile.ps1`): if
   `winget.exe`, `pwsh.exe`, `git.exe`, `gh.exe`, or `copilot.exe` is already
   on PATH, use it. Never download from 0 when present.
3. **App Installer must come from the pinned release** (v1.29.380) with
   SHA-256 verification — same hashes as `src/windows-dev-config/steps/_winget.ps1`.
   Prefer the offline cache at `%LOCALAPPDATA%\DevConfig\cache\` when present.
4. **Terminal-only**: no VS Code, no Visual Studio, no Oh My Posh.
   Starship prompt. Rust uses the GNU toolchain (`rust-cli` workload).
5. **State file** `%LOCALAPPDATA%\DevConfig\profile-state.json` marks
   completed steps; re-runs skip them. `-DryRun` uses a throwaway state file.
6. **PS 5.1 + pwsh 7 compatible**: no `-AsHashtable` on `ConvertFrom-Json`
   (5.1-only APIs break the sandbox logon, which runs PS 5.1).

## Quick verification (host, ~5s)

```powershell
pwsh -NoProfile -File dev-profile.ps1 -ListOnly          # step plan only
pwsh -NoProfile -File dev-profile.ps1 -DryRun            # orchestration only
pwsh -NoProfile -File dev-profile.ps1 -PlanOnly         # bootstrap + plan-validate
pwsh -NoProfile -File dev-profile.ps1 -BootstrapOnly    # bootstrap stage only
```

## Fresh-machine / sandbox test

Windows Sandbox has **no winget, no pwsh, no WSL** in its base image — the
engine cannot recover from missing winget on its own, which is why the
bootstrap stage exists. Test with `-PlanOnly` first:

1. Seed the offline cache on the host (once):
   ```powershell
   $c = "$env:LOCALAPPDATA\DevConfig\cache"; New-Item $c -ItemType Directory -Force
   # Download the two pinned v1.29.380 assets from GitHub, verify SHA-256
   # against _winget.ps1 (65DEA9C0... msixbundle, BA875AFE... deps zip).
   ```
2. Map the cache into the sandbox and run:
   ```powershell
   Start-Process 'C:\Windows\System32\WindowsSandbox.exe' -ArgumentList 'planonly.wsb'
   # LogonCommand runs dev-profile.ps1 -PlanOnly; logs go to a mapped folder.
   ```
3. Confirm output: `App Installer 1.29.380 installed`, then `[plan-ok]`
   lines for every stage, ending `PLAN-ONLY OK`. Only then run the full
   install (it will take hours on throttled egress — the bootstrap installs
   first, so the rest follows).

Sandbox quirks: `LogonCommand` runs under PS 5.1; use a `.cmd` launcher or
direct `powershell.exe -Command` (not nested quoting). To stop a hung VM:
`hcsdiag list` → `hcsdiag kill <id>` (elevated; `taskkill` won't work).

## Debugging missing tools

| Symptom | Cause / fix |
|---|---|
| `winget` not found in sandbox | Base image has no App Installer — run bootstrap stage first |
| `starship init pwsh` error | Starship wants `starship init powershell` (fixed in `steps/starship.ps1`) |
| llama.cpp 403 / rate limit | Set `$env:GITHUB_TOKEN = gh auth token` (done automatically) |
| llama.cpp "asset not found" | Catalog pinned CUDA 13.3 which upstream dropped; now 13.5 |
| pytorch venv pip broken | `Repair-PytorchVenvPip` in `dev-profile.ps1` re-installs pip |
| rust build fails `link.exe` | MSVC toolchain needs VS — use `rust-cli` (GNU toolchain) |

## Files

- `dev-profile.ps1` — entry point, bootstrap stage, state tracking
- `src/windows-dev-config/workloads/{terminal-dev,powershell-cli,rust-cli,sql-terminal}.ps1`
- `src/windows-dev-config/steps/{starship,rust-gnu}.ps1`
- `src/Workloads/_common/ai-catalog.psd1` — llama.cpp CUDA 13.5 pin
- `devprofile-test/` — sandbox harness (`.wsb` configs, probes, logs) — gitignored
