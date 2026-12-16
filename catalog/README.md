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
| `packages` | `name`, `displayName`, winget `ids` with their conditions, `install` (method, `intent`: `install-or-upgrade` or `install-if-missing` for packages that update themselves, runtime version, operations), and `uninstall` (keep, order, additional ids, operation). |
| `phases` | Each phase file's settings (`kind: registry`: key, value, type, reset value) and steps (`kind: step`), with the `actions` that run them. Workloads that pass a phase packages, components, or extensions name the `parameter`; a components or extensions phase also names its `effect` (`visualstudio.components` or `vscode.extensions`). |
| `workloads` | `kind` (`devconfig` runs phases; `ai-scenario` runs `Workloads/<id>/install.ps1`), display text, `actions`, `minimumOSVersion`, notes, the phases with their `steps`, `packages`, `components`, and `extensions`, `launchers`, and for `local-ai` its `runtimes`. |

## Notes

- **IDs are stable.** Item IDs are `<phase id>/<name>` (for example `registry-system/Sudo`); `-Skip` and progress events use them. Package IDs are winget IDs. Workload IDs are the `-Workload` and `-Scenario` names.
- **What runs for an action.** A workload runs each phase whose `actions` include it (all of them when `actions` is absent), in order; on Uninstall, in `uninstallPhaseOrder`. In a phase, an item runs when its `actions` include the action and, if the workload lists `steps`, it's one of them. On Uninstall a registry item is set to `resetValue`, or its value is removed when there's none.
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

The check fails when a workload names a phase, package, or step that isn't defined; a launcher passes arguments other than its workload's, or an action the workload doesn't support; a launcher exists that no workload lists; `bootstrap.parameters` differs from `bootstrap.ps1`; a phase file decides by action itself; or the digest or a generated docs table is stale. The tables between `<!-- generated from definitions.json: ... -->` markers in `windows-dev-config/README.md`, `workloads.md`, and `ai-workloads.md` are written from the definitions; don't edit them by hand.