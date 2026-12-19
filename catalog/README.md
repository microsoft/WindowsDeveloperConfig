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
| `phases` | Each phase's operations, in the order they run: settings (`kind: registry`: key, value, type, reset value) and steps (`kind: step`, with `settings` they apply and an `uninstallDescription` when Uninstall cleans them up), with the `actions` that run them. A phase that takes a workload's list names its `input` (`packages`, `components`, or `extensions`); a components or extensions phase also names its `effect` (`visualstudio.components` or `vscode.extensions`). |
| `workloads` | `kind` (`devconfig` runs phases; `ai-scenario` runs `Workloads/<id>/install.ps1`), display text, `actions`, `minimumOSVersion`, notes, the phases with their `steps`, `packages`, `components`, and `extensions`, `launchers`, and for `local-ai` its `runtimes`. |

## Showing items

The file says what setup does, not what state the machine is in. Show it; don't evaluate it.

- **Kinds.** An item is `kind: registry` (a value, under `registry`) or `kind: step` (script-owned: only its `name`, `description`, and any `settings`). A package installs with `install.method: winget`. A phase's `effect` says what the workload's `components` or `extensions` are. A workload is `devconfig` or `ai-scenario`, one script whose installs depend on the hardware. Each of these is a closed set: adding a value is a major version, so a document you accept has none you don't know.
- **Titles.** A package shows `displayName`, or `name` when that's `null`. An item or setting shows `description`, or `name` when it has none. A workload phase shows its `title`; in the `devconfig` workload, `titles.Partial` replaces it for Standard.
- **Detection.** A registry item is done when the value equals `value`. Setup checks a package with WinGet by id. Its `ids[].detect` are display hints only: `arpDisplayName` (the exact Apps & Features name) or `arpDisplayNamePrefix`, `commands` (bare `.exe`, `.cmd`, or `.bat` names on PATH), and `paths` (rooted at one `%VAR%`, no `..`). `{}` means none are verified. Never run them; they can disagree with WinGet. Steps declare no detection.
- **Reset.** Uninstall sets a registry item to `resetValue`, or removes the value when there's none. That's the cleanup target, not the value the machine had before. A package is uninstalled unless `uninstall.keep` is `true`; `uninstall.operation` names its extra cleanup. A step cleans up in its own script.
- **Elevation.** Writing an `HKLM` value needs administrator rights.
- **Not declared:** dependencies between items, which items need a restart, and security impact. Unknown doesn't mean none.
- **Order** is the order setup runs things, not a dependency plan.

## Notes

- **IDs are stable.** Item IDs are `<phase id>/<name>` (for example `registry-system/Sudo`), the same for every action: Uninstall resets or cleans up an item under its own ID. Packages, their operations, and their settings are `packages/<name>` (for example `packages/Python`, `packages/PythonRuntime`). `-Skip`, a workload's `steps`, and progress events use these IDs; `-Skip` also takes a package's winget IDs. Workload IDs are the `-Workload` and `-Scenario` names.
- **What runs for an action.** The definitions decide; the scripts only implement each operation, and a phase that implements one the definitions don't declare, or leaves one out, fails before it changes anything. A workload runs each phase whose `actions` include it (all of them when `actions` is absent), in order; on Uninstall, in `uninstallPhaseOrder`. In a phase, setup runs the items in the order listed, and Uninstall in reverse. An item runs when its `actions` include the action and, if the workload lists `steps`, it's one of them. On Uninstall a registry item is set to `resetValue`, or its value is removed when there's none; a step's settings are reset, then its cleanup runs if it has an `uninstallDescription`. The packages phase installs each package the workload lists, then its operations and settings; Uninstall undoes those, then removes the packages in `uninstall.order`. Every Uninstall operation is best-effort.
- **Alternatives.** A value that depends on the machine is `{ "oneOf": [ { "when": <condition>, "value": ... } ] }`. Use the first entry whose condition matches. A condition is exactly one of `{ "architecture": "AMD64" | "ARM64" }`, `{ "edition": "client" | "server" }`, or `{ "default": true }`, which matches every machine. A package's `ids` uses the same conditions.
- **`displayName` can be `null`.** Fall back to `name`.
- **`oneLiner` is for display.** Run the bootstrap with `-Ref <sha>` instead, so what runs matches the catalog.
- **Not here yet:** the AI support matrix stays in [`Workloads/_common/ai-catalog.psd1`](../Workloads/_common/ai-catalog.psd1) for now.

## Editing

Edit `src/windows-dev-config/definitions.json`, then:

```powershell
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1          # check, update the pinned digest, regenerate the docs tables
pwsh -NoProfile -File .\src\tools\generate-catalog.ps1 -Check   # verify, as CI does
```

The check fails when a workload names a phase, package, or step that isn't defined; a launcher passes arguments other than its workload's, or an action the workload doesn't support; a launcher exists that no workload lists; `bootstrap.parameters` differs from `bootstrap.ps1`; two operations share an ID; a phase has no `steps/<id>.ps1`; or the digest or a generated docs table is stale. Launchers are checked with `bootstrap.ps1`'s own `Assert-DevConfigBootstrapArguments`. Which operations each phase runs, and in what order, is checked by `src/tests/catalog/unit.ps1`: it runs every phase in plan-only mode and compares the plan with the definitions. The tables between `<!-- generated from definitions.json: ... -->` markers in `windows-dev-config/README.md`, `workloads.md`, and `ai-workloads.md` are written from the definitions; don't edit them by hand.