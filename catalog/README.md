# Windows Dev Config catalog

[`windows-dev-config/definitions.json`](../windows-dev-config/definitions.json) is the catalog. It's not a description generated from the scripts: it's the file the setup scripts themselves read to decide what to install, set, and clean up. It holds the packages (winget ids, versions, install and cleanup operations), the settings and steps of every phase (with the actions that apply them), the workloads (phases, steps, packages, Visual Studio components, VS Code extensions, supported actions, and launchers with their bootstrap arguments), the local AI runtimes, and the parameters `bootstrap.ps1` accepts.

- **Fetch (per commit, immutable):** `https://raw.githubusercontent.com/microsoft/WindowsDeveloperConfig/<sha>/windows-dev-config/definitions.json`. Anonymous; use the full 40-character SHA. That's the signed release copy, byte-for-byte what `bootstrap.ps1 -Ref <sha>` runs. `src/windows-dev-config/definitions.json` is the editable source; it reaches the signed tree in the next release.
- **Latest:** the same path at `main`. It's for browsing: it moves with `main` and doesn't tell you its commit, so programs follow the [consumer contract](#consumer-contract) and fetch per commit.
- **Integrity:** the signed `windows-dev-config/steps/_definitions.ps1` at the same commit pins the file's SHA-256 in `$Script:DevConfigDefinitionsSha256`, computed with CRLF read as LF. The scripts refuse a file that doesn't match before parsing it. A consumer that trusts the Microsoft Authenticode signature can check the same digest; otherwise HTTPS from the same commit is the integrity.
- **Schema:** [`definitions.schema.json`](definitions.schema.json) (JSON Schema 2020-12).
- **Checked by:** [`src/tools/generate-catalog.ps1`](../src/tools/generate-catalog.ps1) in the [`Catalog`](../.github/workflows/catalog.yml) workflow on every PR and every push to `main`.

## Versioning

`schemaVersion` is `"<major>.<minor>"`, currently `"1.0"`.

- **Minor versions only add:** new optional properties, new items, and new values in fields documented as open. Accept any minor of a major you support, and ignore properties you don't know. The published schema allows them, so a document from a newer minor still validates.
- **Major versions break:** a property removed, renamed, or required, or a meaning changed. Reject a major you don't support, and show or run nothing.
- This repository validates against a strict copy of the schema (unknown properties rejected), so it never publishes a property the schema doesn't declare.

## Consumer contract

1. **Resolve `main` to a full 40-character SHA** and record it, with its date, as the catalog version. Either works:
   - `GET https://api.github.com/repos/microsoft/WindowsDeveloperConfig/commits/main` (JSON: `sha` and `commit.committer.date`; with `Accept: application/vnd.github.sha` the body is just the SHA)
   - `git ls-remote https://github.com/microsoft/WindowsDeveloperConfig refs/heads/main`
2. **Fetch `windows-dev-config/definitions.json`** at that SHA.
3. **Validate, fail closed.** Reject the document, and show or run nothing, unless its major `schemaVersion` is one you support and it validates against that major's schema.
4. **Run.**
   - Download `bootstrap.path` at the SHA and verify its Microsoft Authenticode signature, as the launchers do.
   - Run it with `-Ref <sha>` and the chosen launcher's `arguments`: `workloads[].launchers[].arguments` or `workloads[].runtimes[].launchers[].arguments`. The `devconfig` workload's launchers are Standard (`Partial`), Full, and Uninstall.
   - Pass each `arguments` key as `-Key value`. `true` means a switch.
   - The bootstrap then downloads the payload from the same commit and checks the same file against its pinned digest, so what you showed is what runs.

## What's in it

| Key | Contents |
| --- | --- |
| `bootstrap` | `path` plus `parameters`: every parameter with its `type`, `default`, `values` (ValidateSet), and `pattern` (ValidatePattern). |
| `packages` | `name`, `displayName`, winget `ids` with their conditions and `detect` hints, `install` (method, `intent`: `install-or-upgrade` or `install-if-missing` for packages that update themselves), its own `operations` after it installs (`kind` `python-runtime` with `inputs.version`, or `nvm-path-variables`, each with `actions`), `settings`, and `uninstall` (keep, order, additional ids, operation). |
| `phases` | Each phase's operations, in the order they run: settings (`kind: registry`: key, value, type, reset value, and `policy` for one set through local Group Policy) and steps (`kind: step`, with `settings` they apply and an `uninstallDescription` when Uninstall cleans them up), with the `actions` that run them. A phase that takes a workload's list names its `input` (`packages`, `components`, or `extensions`); a components or extensions phase also names its `effect` (`visualstudio.components` or `vscode.extensions`). |
| `workloads` | `kind` (`devconfig` runs phases; `ai-scenario` runs `Workloads/<id>/install.ps1`), display text, `actions`, `minimumOSVersion`, notes, the phases with their `steps`, `packages`, `components`, and `extensions`, `launchers`, and for `local-ai` its `runtimes`. |

## Showing items

The file says what setup does, not what state the machine is in. Show it; don't evaluate it.

- **Kinds.** An item is `kind: registry` (a value, under `registry`) or `kind: step` (script-owned: only its `name`, `description`, and any `settings`). A package installs with `install.method: winget`. A phase's `effect` says what the workload's `components` or `extensions` are. A workload is `devconfig` or `ai-scenario`, one script whose installs depend on the hardware. Each of these is a closed set: adding a value is a major version, so a document you accept has none you don't know.
- **Titles.** A package shows `displayName`, or `name` when that's `null`. An item or setting shows `description`, or `name` when it has none. A workload phase shows its `title`; in the `devconfig` workload, `titles.Partial` replaces it for Standard.
- **Detection.** A registry item is done when the value equals `value`; with `policy: "machine"`, setup also checks its entry in the machine's local Group Policy (`Registry.pol`), since the value alone can read as set while the policy isn't. Setup checks a package with WinGet by id. Its `ids[].detect` are display hints only: `arpDisplayName` (the exact Apps & Features name) or `arpDisplayNamePrefix`, `commands` (bare `.exe`, `.cmd`, or `.bat` names on PATH), and `paths` (rooted at one `%VAR%`, no `..`). `{}` means none are verified. Never run them; they can disagree with WinGet. Steps declare no detection.
- **Reset.** Uninstall sets a registry item to `resetValue`, or removes the value when there's none; a `policy: "machine"` item is also removed from local Group Policy (Not Configured), because removing only the value is undone at the next Group Policy refresh. That's the cleanup target, not the value the machine had before. A package is uninstalled unless `uninstall.keep` is `true`; `uninstall.operation` names its extra cleanup. A step cleans up in its own script.
- **Elevation.** Writing an `HKLM` value needs administrator rights. Setup runs in two phases: an elevated `machine` phase and a `user` phase as the signed-in user, without administrator rights. An item's `scope` and a package's `install.scope` say which phase applies it. Without one, a registry item follows its hive (`HKLM` or `policy: "machine"`: `machine`; `HKCU`: `user`) and a step or package is `machine`. Uninstall runs everything in one elevated run.
- **Not declared:** dependencies between items, which items need a restart, and security impact. Unknown doesn't mean none.
- **Order** is the order setup runs things, not a dependency plan.

## Notes

- **IDs are stable.** Item IDs are `<phase id>/<name>` (for example `registry-system/Sudo`), the same for every action: Uninstall resets or cleans up an item under its own ID. Packages, their operations, and their settings are `packages/<name>` (for example `packages/Python`, `packages/PythonRuntime`). `-Skip`, a workload's `steps`, and progress events use these IDs; `-Skip` also takes a package's winget IDs. Workload IDs are the `-Workload` and `-Scenario` names.
- **What runs for an action.** The definitions decide; the scripts only implement each operation, and a phase that implements one the definitions don't declare, or leaves one out, fails before it changes anything. A workload runs each phase whose `actions` include it (all of them when `actions` is absent), in order; on Uninstall, in `uninstallPhaseOrder`. In a phase, setup runs the items in the order listed, and Uninstall in reverse. An item runs when its `actions` include the action and, if the workload lists `steps`, it's one of them. On Uninstall a registry item is set to `resetValue`, or its value is removed when there's none; a step's settings are reset, then its cleanup runs if it has an `uninstallDescription`. The packages phase installs each package the workload lists, then its operations and settings; Uninstall undoes those, then removes the packages in `uninstall.order`. Every Uninstall operation is best-effort.
- **Alternatives.** A value that depends on the machine is `{ "oneOf": [ { "when": <condition>, "value": ... } ] }`. Use the first entry whose condition matches. A condition is exactly one of `{ "architecture": "AMD64" | "ARM64" }`, `{ "edition": "client" | "server" }`, or `{ "default": true }`, which matches every machine. A package's `ids` uses the same conditions.
- **`displayName` can be `null`.** Fall back to `name`.
- **`oneLiner` is for display.** Run the bootstrap with `-Ref <sha>` instead, so what runs matches the catalog.
- **Not here yet:** the AI support matrix stays in [`Workloads/_common/ai-catalog.psd1`](../Workloads/_common/ai-catalog.psd1) for now.

## Run progress events (v1.1)

`bootstrap.ps1 -Progress` (or `dev-config.ps1 -Progress`) makes a preset or workload run
write machine-readable progress. It is opt-in and additive: the console text and the
log stay as they are. `-Progress` cannot be combined with `-Scenario`.

- **File**: setup (`Full`, `Partial`) writes `<workload>-progress.jsonl` in the signed-in
  user's `%LOCALAPPDATA%\CalmOS` (`devconfig-progress.jsonl` for presets). Setup runs in a
  machine phase (elevated) and a user phase (the signed-in user, not elevated); the user
  phase owns this file and copies in the machine phase's events as they happen, so one
  file covers the whole run. The elevated machine phase writes only its own copy in the
  install folder, which only Administrators and SYSTEM can write, and never writes to the
  user's folder. Cleanup (`Uninstall`) still runs as one elevated run and writes the file
  next to `dev-config.ps1` (`%ProgramData%\CalmOS`). The path isn't a parameter. A direct
  `-AllowUnsigned` run from a folder other users can change writes no machine-phase events,
  with a warning. Runs started by `bootstrap.ps1` always install to a protected folder.
  Started from an elevated window, setup can't write the user's folder until the user
  phase starts, so the file is replaced only then, with the machine phase's events copied in;
  until that point it still holds the previous run. Tools that follow a run start setup from a
  window that isn't elevated.
- **Format**: UTF-8 without BOM, one JSON object per line (`\n`). A fresh run starts
  a new file. After the WSL reboot the resumed run appends to it, like the log. A run
  appends only to a file whose first event has its `runId`; a file that holds another
  run is started over. If the file stays locked so the run can't read it, the run
  writes no more events to it.
  Read it as it grows: a line is complete once its `\n` is written. Open it with
  `FileShare.ReadWrite` (and `Delete`) so the run can keep writing while you read.
  The run retries a write briefly while another program holds the file without sharing writes,
  then drops that event; any other write error drops it at once, and a started write is never repeated.
- **Every event** has `v` (`1`), `ts` (UTC, `yyyy-MM-ddTHH:mm:ss.fffZ`), `runId`
  (32 hex characters, the same before and after the reboot) and `event`.

| `event` | Extra fields | When |
| --- | --- | --- |
| `run.start` | `action`, `workload`, `phaseCount`, `minor` | A fresh run starts. Once per run. |
| `run.resume` | `action`, `workload`, `phaseCount`, `minor` | The run continues after the reboot. |
| `phase.start` | `index` (1-based), `count`, `id` (phase file name, such as `registry-system`), `title`, `scope` (`machine` or `user`; absent when one process runs every step, as in cleanup) | Before each phase. A phase file with steps for both phases starts once in each, machine phases first, numbered together. |
| `step.start` | `id`, `title` | Before a step that isn't already done is applied (the console's `->` line). |
| `step.progress` | `id`, `phase`, `stage` (`downloading` or `installing`), optional `percent` (0-100), optional `bytes` and `total` (downloaded and expected bytes) | While a package installs or upgrades, between its `step.start` and `step.end`. At most four a second per step; a new `stage` is always written. |
| `step.end` | `id`, `status`, optional `message`, optional `hresult` | Each step's result. |
| `reboot.pending` | `reason` (`restartRequired`) | Setup is about to restart Windows, after `run.end`. A `-RestartWhenNeeded` resume task appends `run.resume` with the same `runId`; running the same command again starts a new file. |
| `run.end` | `status` (`completed` or `failed`), `exitCode` (`0`, `1`, or `3010` when a restart is needed), `changed`, `alreadyOk`, `flagged`, `restartRequired`, optional `message` | The run finished or stopped. Once per run: after the user phase, or after a machine phase that failed, since the user phase then doesn't start. Counts are the console summary's, cover both phases and include steps before the reboot. |

`status` is `alreadyOk`, `changed`, `flagged` (best-effort or unconfirmed; the run
continues), `restartPending` (finishes after Windows restarts), `skipped` (left out with
`-Skip`; never checked) or `failed` (the run stops). `hresult` (`0x` plus 8 hex digits) is only
present when the failure, or an exception inside it, carried a specific one, such as the WinGet error
code inside a failed module install; codes that only name a .NET or PowerShell exception type are left out. Step `id` is `<phase>/<step>`, the same
id `definitions.json` uses for settings and steps. Package
steps are `packages/<name>`, where `<name>` is the name of the package, or of its operation or setting. Uninstall
uses the same ids: removing a package, resetting a setting, and cleaning up a step each report
the item's own id. After the
reboot a phase whose steps are all done prints one summary line on the console, but
still reports a `step.end` with `alreadyOk` for each step. If the saved run state is
missing after the reboot, the resumed run starts a new file with a new `runId`,
beginning with `run.resume`.

`step.progress` comes from the WinGet module's own progress, so a run that falls back to `winget.exe`
reports none, and a package step can go from `step.start` straight to `step.end`. `bytes` and
`total` are only present while a download's size is known; the module reports them in
tenths of a MB, so they are approximate. `percent` is absent when the module doesn't report one.

Compatibility: within `v: 1`, changes are additive only. `minor` on `run.start` and
`run.resume` says which additions a run can write: `1` adds `step.progress`; a run
without `minor` writes none of them. New events and new optional
fields may appear, so ignore ones you don't know. Existing fields keep their names,
types and meaning. Anything else is `v: 2`. Treat `message` and `title` as untrusted
display text. The signed release carries `-Progress` only after these scripts are signed
and published.

## Editing

Edit `src/windows-dev-config/definitions.json`, then:

```powershell
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1          # check, update the pinned digest, regenerate the docs tables
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1 -Check   # verify, as CI does
```

The check fails when a workload names a phase, package, or step that isn't defined; a launcher passes arguments other than its workload's, or an action the workload doesn't support; a launcher exists that no workload lists; `bootstrap.parameters` differs from `bootstrap.ps1`; two operations share an ID; a phase has no `steps/<id>.ps1`; or the digest or a generated docs table is stale. Launchers are checked with `bootstrap.ps1`'s own `Assert-DevConfigBootstrapArguments`. Which operations each phase runs, and in what order, is checked by `src/tests/catalog/unit.ps1`: it runs every phase in plan-only mode and compares the plan with the definitions. The tables between `<!-- generated from definitions.json: ... -->` markers in `windows-dev-config/README.md`, `workloads.md`, and `ai-workloads.md` are written from the definitions; don't edit them by hand.