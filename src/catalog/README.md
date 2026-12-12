# Source preset and workload references (prototype v3)

**Yes: a prototype can bundle these reference files**, then fetch the same format
at a pinned revision later. This is the unsigned **description** contract, not a
new execution interface or the behavior of the currently signed payload.

| File | Purpose |
| --- | --- |
| `presets.schema.json` | Strict JSON Schema 2020-12; `schemaVersion: 4`, `capabilityVersion: 3`. |
| `windows-dev-config.presets.json` | Generated Standard, Full and all 20 workload descriptions from `src/`. |
| `windows-dev-config.presets.json.sha256` | SHA-256 of exact UTF-8/no-BOM/LF catalog bytes. Integrity, not a signature. |

The existing [`catalog/` v1](../../catalog/README.md) remains unchanged and describes
the signed release tree. **Never display v3 as a preview of running v1's signed
bootstrap**, even at the same commit: the source and signed trees can differ.
No signatures or trust checks are removed. This change does not sign or publish
the new registry handler. v2 (presets only) stays readable at commit
`0f45eda57d3a54be7fb6b0b031dcdb94de68ac40`. Development execution still requires the existing
explicit unsigned-development path; consuming these JSON files requires no execution.

## Shared declarations, not another inventory

`src/tools/generate-catalog.ps1 -SourcePresets` reuses #206's fail-closed AST
reader over the source workload, phase tables, package catalog, and step declarations.
There is no hand-maintained Standard/Full or workload item list. The existing declaration
names supply identities and preset membership; descriptions and values come from
the same declarations used by the phases.

`Get-DevConfigRegistryOperation` in `steps/_registry.ps1` normalizes registry
declarations into named `registry.set` / `registry.remove` effects.
**Both `New-DevConfigRegistryStep` execution and generation use it**, including
zero values, type defaults, explicit reset targets, and removal on reset when no
target exists. The generator only loads its own local pure helper, never an input
tree's scripts, and rejects a different input helper revision. Other source code
is read as data, not executed.

## Consumer contract

1. Choose one full Git commit SHA containing these files. Fetch all three from
   `https://raw.githubusercontent.com/microsoft/WindowsDeveloperConfig/<sha>/src/catalog/<file>`,
   or bundle their exact bytes. Do not fetch a schema or checksum independently from `main`.
2. Record provenance **outside** the fetched documents, for example in the prototype's
   bundle manifest: repository, full revision, catalog/schema paths, and their SHA-256
   hashes. A commit-containing file cannot embed its own containing commit SHA.
3. Check the catalog checksum, validate against the pinned schema, and reject
   unsupported `schemaVersion`, `capabilityVersion`, or required capabilities.
   JSON Schema does not enforce cross-references: also reject duplicate IDs,
   missing item/group references, incorrect preset/action mappings, and inconsistent
   handlers/capabilities (`Assert-DevConfigPresetReferences` is the generator reference).
4. Render a preset's `itemIds` grouped by `groupId`, sorting groups by `groups[].order`
   and items by `order`. Use the group `title`, or `titleWhenStandard` when non-null
   for Standard. `scriptAction` maps Standard to `Partial` and Full to `Full`; it is
   not permission or an argument list to execute.
   Render a workload by walking its own `phases[]` in array order with each phase's
   `title`, listing the workload's `itemIds` whose `groupId` matches, sorted by item
   `order`. Don't use global group order or titles for workloads: WinUI runs
   Visual Studio workloads before WinUI templates (the `copilot` group), which is
   the reverse of global group order.
5. Substitute `{commit}` in source URLs with the recorded revision. Treat all strings
   as untrusted display text. **Never evaluate condition strings**, including package
   architecture alternatives, registry `oneOf[].when`, or workload
   `minimumOSVersion.alternatives[].conditionText`.
6. Preserve `execution.supported: false`. App-native APIs, navigation, localization,
   runtime detection, selection, and execution remain app-owned and out of scope.

The bundled consumer and a future discovery consumer can share this exact parser.
Discovery must first resolve a full revision and still validate everything; it
must not automatically change the machine when a catalog changes.

## Workloads

`workloads[]` follows the v1 catalog's 20 workloads and order. Engine workloads
(`kind: engine`) are read from `src/windows-dev-config/workloads/*.ps1` with the
same AST reader. They share the preset items they reuse (for example
`registry-system/DeveloperMode`, `packages/Go`) and use the same phase groups.
`phases[]` carries the workload's own phase titles; new groups (`typescript`,
`visual-studio`, `vscode-extensions`, `powershell-analyzer`, `rust-toolchain`,
`ai-scenarios`) are appended after the preset groups.

- A workload-parameterized step gets its own identity,
  `workloads/<workload>/<phase>/<Step>`, with a typed effect:
  `visualstudio.components/1` (Visual Studio components) or `vscode.extensions/1`
  (VS Code extensions). Each value lists display-only `alternatives`.
- AI scenarios (`kind: ai-scenario`) stay one opaque `script.scenario/1` item,
  `workloads/<id>/scenario`, with the `src/Workloads/<id>/install.ps1` entry point.
  `variants[]` come from the AI capability matrix in `_common/ai-catalog.psd1`
  (architecture, vendor, backend, status, acquisition). Matrix rows for
  `pytorch-triton` and `vendor-toolkit` aren't workloads and are omitted.
  `local-ai` lists its `runtimes[]` instead.
- `requiredCapabilities` on each preset and workload is the union of its items'.
  Reject the entry when you don't support one.
- `scriptArguments` and `oneLiner` are display data from the v1 catalog, not a
  command to run. Detection, reset, restart, applicability and dependencies stay
  `unknown` unless a shared registry declaration states them.
## Meaning and limits

- Stable item IDs are `<phase>/<declaration Name>`; package IDs use
  `packages/<catalog Name>` (not a machine-specific WinGet variant); workload-only
  IDs start with `workloads/<workload>/`.
  Retain IDs when editing an item; changing a Name intentionally appears as
  removal/addition in a future semantic diff. Never use array indices as identity.
- Presets reference shared items. Their `effect` contains the declared desired
  value/intent, not current machine state. Order is **display order**, not an
  independently executable dependency plan. Current shared registry declarations
  have the same target in both presets. Divergent per-preset registry tables fail
  generation rather than silently showing Full's target for Standard; exporting
  such overrides requires a later explicit contract.
- Capability vocabulary version **3** has `registry.value/1`, `package.winget/2`,
  `script.step/1`, `visualstudio.components/1`, `vscode.extensions/1` and
  `script.scenario/1`. These are description handler IDs, not app API names.
  Known-shaped new items/values need no app release; new capabilities need consumer
  support. Any shape change (including added fields) needs a schema version bump.
- Registry `type` describes the registry value type; Binary `value` is uppercase,
  space-separated hex bytes. Detection only describes registry value equality:
  no assertion that Windows honors it. Script-owned steps remain opaque, and a
  package's intent does not exhaust its package-specific follow-up setup.
- `package.winget/2` adds optional `effect.alternatives[].detect` hints from each
  package's `Detect` declaration in `steps/packages.ps1` (`@{}` = none verified):
  `arpDisplayName` (exact, e.g. from `InnoUninstall`) or `arpDisplayNamePrefix`,
  `commands` (bare `.exe`/`.cmd`/`.bat` names on PATH) and `paths` (rooted at one
  `%VAR%`, no `..`). They are display hints only, never executed; setup itself
  checks WinGet by package id and can disagree. `detection.status` is `hints`
  when any alternative has them, otherwise `unknown`. Contains/localized matches
  are not expressible and stay undeclared.
- `reset.status: declared` describes only an uninstall registry target/removal.
  It does **not** restore a previous value or promise a full reset of a feature.
  Custom/script cleanup stays `unknown`. Registry descriptions can overlap opaque
  steps that apply them: do not count them as independently selectable operations.
- Dependencies and applicability remain explicitly `unknown`; per-item restart
  is unknown, security is `not-assessed`, and non-HKLM elevation is unknown.
  These are not assurances of safety or absence of dependencies. Standing reboot/
  sign-out hints come from the workload; existing setup still elevates as before.
- Full to Standard is **not rollback**. No preset PlanOnly, Exclude/Skip selection,
  review/run/resume revision enforcement, or semantic update execution is added.
  Those require a later planning/selection contract and signed implementation.

## Run progress events (v1)

`bootstrap.ps1 -Progress` (or `dev-config.ps1 -Progress`) makes a preset or workload run
write machine-readable progress. It is opt-in and additive: the console text and the
log stay as they are. `-Progress` cannot be combined with `-Scenario`.

- **File**: `<workload>-progress.jsonl` next to `dev-config.ps1` and its
  `<workload>-log.txt` (`%ProgramData%\CalmOS\devconfig-progress.jsonl` for presets).
  The path isn't a parameter because the run is elevated. It writes only inside its
  own install folder, which only Administrators and SYSTEM can write. A direct
  `-AllowUnsigned` run from a folder other users can change prints a warning and
  writes no progress. Runs started by `bootstrap.ps1` always install to a protected folder.
- **Format**: UTF-8 without BOM, one JSON object per line (`\n`). A fresh run starts
  a new file. After the WSL reboot the resumed run appends to it, like the log.
  Read it as it grows: a line is complete once its `\n` is written. Open it with
  `FileShare.ReadWrite` (and `Delete`) so the run can keep writing while you read.
  The run retries a locked write briefly, then drops that event.
- **Every event** has `v` (`1`), `ts` (UTC, `yyyy-MM-ddTHH:mm:ss.fffZ`), `runId`
  (32 hex characters, the same before and after the reboot) and `event`.

| `event` | Extra fields | When |
| --- | --- | --- |
| `run.start` | `action`, `workload`, `phaseCount` | The elevated worker starts a fresh run. |
| `run.resume` | `action`, `workload`, `phaseCount` | The run continues after the reboot. |
| `phase.start` | `index` (1-based), `count`, `id` (phase file name, such as `registry-system`), `title` | Before each phase. |
| `step.start` | `id`, `title` | Before a step that isn't already done is applied (the console's `->` line). |
| `step.end` | `id`, `status`, optional `message`, optional `hresult` | Each step's result. |
| `reboot.pending` | `reason` (`restartRequired`) | Setup is about to restart Windows, after `run.end`. A `-RestartWhenNeeded` resume task appends `run.resume` with the same `runId`; running the same command again starts a new file. |
| `run.end` | `status` (`completed` or `failed`), `exitCode` (`0`, `1`, or `3010` when a restart is needed), `changed`, `alreadyOk`, `flagged`, `restartRequired`, optional `message` | The run finished or stopped. Counts are the console summary's and include steps before the reboot. |

`status` is `alreadyOk`, `changed`, `flagged` (best-effort or unconfirmed; the run
continues), `restartPending` (finishes after Windows restarts), `skipped` (left out with
`-Skip`; never checked) or `failed` (the run stops). `hresult` (`0x` plus 8 hex digits) is only
present when the failure carried a specific one. Step `id` is `<phase>/<step>`, the same
id the [`catalog/` v1](../../catalog/README.md) uses for settings and steps. Package
steps are `packages/<name>`, where `<name>` is the catalog package's `name`. Uninstall
uses the cleanup step names: `packages/<name>Cleanup` for a package (except
`packages/UvCleanup` for `UV` and `packages/NvmCleanup` for `nvmForNode`), `<phase>/<name>Reset`
for a setting, and the catalog's `uninstallSteps[].id` for the rest. After the
reboot a phase whose steps are all done prints one summary line on the console, but
still reports a `step.end` with `alreadyOk` for each step. If the saved run state is
missing after the reboot, the resumed run starts a new file with a new `runId`,
beginning with `run.resume`.

Compatibility: within `v: 1`, changes are additive only. New events and new optional
fields may appear, so ignore ones you don't know. Existing fields keep their names,
types and meaning. Anything else is `v: 2`. Treat `message` and `title` as untrusted
display text. The signed release carries `-Progress` only after these scripts are signed
and published. Until then the catalog's `bootstrap.parameters` doesn't list it.

## Regenerate and check

```powershell
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1 -SourcePresets
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1 -SourcePresets -Check
pwsh -NoProfile -File .\src\tests\catalog\unit.ps1
```

The existing catalog unit entry point also checks v3 and the registry handler.
The registry-only checks can run on both supported shell editions:
`powershell.exe -NoProfile -File .\src\tests\catalog\registry-operation-checks.ps1`.
Promoting source metadata to signed-release truth requires a subsequent signing
and release-catalog change; merely copying v3 into the prototype does not do that.
