#Requires -Version 7.4
<#
.SYNOPSIS
    Checks src/windows-dev-config/definitions.json and writes what's derived from it: the digest the scripts
    pin, and the generated tables in the docs.

.DESCRIPTION
    definitions.json is the source of truth for the packages, settings, steps, and workloads the setup scripts
    apply. The scripts read it at run time, and its signed release copy (windows-dev-config/definitions.json) is
    the published catalog. Nothing here reads the scripts' control flow or the docs' formatting.

    The check validates definitions.json against catalog/definitions.schema.json (with unknown properties
    rejected), and fails when:
      - a workload names a phase, package, or step that isn't defined, or a step for an action it doesn't run;
      - two operations share an id, or an operation's cleanup isn't described the way its actions need;
      - a launcher passes bootstrap arguments other than the ones its workload lists, a workload id that isn't
        its own, or an action the workload doesn't support, or bootstrap.ps1 rejects them (checked with the
        bootstrap's own Assert-DevConfigBootstrapArguments, not a copy of its rules);
      - a launcher script exists that no workload lists, or bootstrap.ps1's parameters differ from
        bootstrap.parameters;
      - a phase has no steps/<phase id>.ps1;
      - the digest in steps/_definitions.ps1 or a generated docs table is stale.

    Which operations a phase runs, and in what order, is checked by running the phases in plan-only mode and
    comparing their plans with the definitions (src/tests/catalog/unit.ps1).

    Without -Check it rewrites the digest and the generated docs tables. With -Check nothing is written.

.PARAMETER RepoRoot
    Repository root. Defaults to the root of this checkout.

.PARAMETER Check
    Fail instead of writing when the digest or a generated docs table is stale.
#>
[CmdletBinding()]
param(
    [string] $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [switch] $Check
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$engine = Join-Path $RepoRoot 'src\windows-dev-config'
$definitionsPath = Join-Path $engine 'definitions.json'
$pinPath = Join-Path $engine 'steps\_definitions.ps1'
$schemaPath = Join-Path $RepoRoot 'catalog\definitions.schema.json'
$problems = [System.Collections.Generic.List[string]]::new()

# ---- schema (strict copy: every object with declared properties rejects others)
function Set-StrictSchema($node) {
    if ($node -is [System.Collections.IDictionary]) {
        if ($node.Contains('properties') -and -not $node.Contains('additionalProperties')) { $node['additionalProperties'] = $false }
        foreach ($key in @($node.Keys)) { Set-StrictSchema $node[$key] }
    } elseif ($node -is [System.Collections.IList]) {
        foreach ($item in $node) { Set-StrictSchema $item }
    }
}
$text = [IO.File]::ReadAllText($definitionsPath)
$schema = [IO.File]::ReadAllText($schemaPath) | ConvertFrom-Json -AsHashtable
Set-StrictSchema $schema
$schemaErrors = $null
$valid = Test-Json -Json $text -Schema ($schema | ConvertTo-Json -Depth 64) -ErrorVariable schemaErrors -ErrorAction SilentlyContinue
if (-not $valid) {
    foreach ($e in @($schemaErrors)) { $problems.Add("definitions.json doesn't match the schema: $($e.Exception.Message)") }
    throw "Definitions check failed:`n - $($problems -join "`n - ")"
}
$d = $text | ConvertFrom-Json -AsHashtable

# ---- references between sections
$packageNames = @($d.packages | ForEach-Object { $_.name })
$phaseById = @{}
foreach ($p in $d.phases) { $phaseById[$p.id] = $p }
foreach ($dup in @($packageNames | Group-Object | Where-Object Count -gt 1)) { $problems.Add("package $($dup.Name) is defined more than once") }
foreach ($dup in @($d.phases.id | Group-Object | Where-Object Count -gt 1)) { $problems.Add("phase $($dup.Name) is defined more than once") }
foreach ($dup in @($d.workloads.id | Group-Object | Where-Object Count -gt 1)) { $problems.Add("workload $($dup.Name) is defined more than once") }
foreach ($p in $d.phases) {
    if (-not $p.Contains('items')) {
        if (-not $p.Contains('input')) { $problems.Add("phase $($p.id) declares no items") }
        continue
    }
    # One id, <phase>/<name>, names an item, and each setting a step applies, for every action.
    $names = @($p.items.name) + @($p.items | ForEach-Object { if ($_.Contains('settings')) { $_.settings.name } })
    foreach ($dup in @($names | Group-Object | Where-Object Count -gt 1)) { $problems.Add("phase $($p.id) defines $($dup.Name) more than once") }
    foreach ($item in $p.items) {
        $label = "item $($p.id)/$($item.name)"
        $uninstall = @($item.actions) -contains 'Uninstall'
        if ($item.Contains('uninstallDescription') -and ($item.kind -ne 'step' -or -not $uninstall)) { $problems.Add("$label has an uninstallDescription but no cleanup to describe") }
        if ($item.kind -eq 'step' -and $uninstall -and -not $item.Contains('uninstallDescription') -and -not $item.Contains('settings')) { $problems.Add("$label runs for Uninstall but describes no cleanup and has no settings to reset") }
    }
}
# Package names, operations, and settings share the packages/<name> ids.
$packageIds = @($d.packages.name) + @($d.packages | ForEach-Object { if ($_.Contains('operations')) { $_.operations.name } }) + @($d.packages | ForEach-Object { if ($_.Contains('settings')) { $_.settings.name } })
foreach ($dup in @($packageIds | Group-Object | Where-Object Count -gt 1)) { $problems.Add("packages/$($dup.Name) names more than one package, operation, or setting") }
foreach ($package in $d.packages) {
    foreach ($operation in @($(if ($package.Contains('operations')) { $package.operations }))) {
        $uninstall = @($operation.actions) -contains 'Uninstall'
        if ($uninstall -ne $operation.Contains('uninstallDescription')) { $problems.Add("package $($package.name) operation $($operation.name) needs an uninstallDescription exactly when it runs for Uninstall") }
    }
}

foreach ($w in $d.workloads | Where-Object { $_.kind -eq 'devconfig' }) {
    $actions = @($w.actions)
    foreach ($entry in $w.phases) {
        $label = "workload $($w.id), phase $($entry.phase)"
        if (-not $phaseById.ContainsKey($entry.phase)) { $problems.Add("$label isn't a defined phase"); continue }
        $phase = $phaseById[$entry.phase]
        $entryActions = if ($entry.Contains('actions')) { @($entry.actions) } else { $actions }
        foreach ($a in $entryActions) { if ($actions -notcontains $a) { $problems.Add("$label runs for $a, which the workload doesn't support") } }
        if ($phase.Contains('input') -and -not $entry.Contains($phase.input)) { $problems.Add("$label lists no $($phase.input)") }
        foreach ($field in 'packages', 'components', 'extensions') {
            if ($entry.Contains($field) -and (-not $phase.Contains('input') -or $phase.input -ne $field)) { $problems.Add("$label lists $field, which that phase doesn't take") }
        }
        foreach ($name in @($(if ($entry.Contains('packages')) { $entry.packages }))) {
            if ($packageNames -notcontains $name) { $problems.Add("$label installs package $name, which isn't defined") }
        }
        if ($entry.Contains('steps')) {
            foreach ($name in $entry.steps) {
                $item = @($(if ($phase.Contains('items')) { $phase.items | Where-Object { $_.name -eq $name } }))
                if ($item.Count -eq 0) { $problems.Add("$label selects $name, which that phase doesn't define"); continue }
                foreach ($a in @($entryActions | Where-Object { $_ -ne 'Uninstall' })) {
                    if (@($item[0].actions) -notcontains $a) { $problems.Add("$label selects $name, which doesn't run for $a") }
                }
            }
        }
    }
    $uninstallPhases = @($w.phases | Where-Object { -not $_.Contains('actions') -or @($_.actions) -contains 'Uninstall' } | ForEach-Object { $_.phase })
    if ($actions -contains 'Uninstall') {
        $order = @($(if ($w.Contains('uninstallPhaseOrder')) { $w.uninstallPhaseOrder }))
        if ($order.Count -and (@($order | Sort-Object) -join ',') -ne (@($uninstallPhases | Sort-Object) -join ',')) {
            $problems.Add("workload $($w.id) uninstallPhaseOrder must list exactly its Uninstall phases ($($uninstallPhases -join ', '))")
        }
    } elseif ($w.Contains('uninstallPhaseOrder')) {
        $problems.Add("workload $($w.id) has an uninstallPhaseOrder but doesn't support Uninstall")
    }
}

# ---- phase files: each phase is implemented in steps/<phase id>.ps1
foreach ($p in $d.phases) {
    $path = Join-Path $engine "steps\$($p.id).ps1"
    # Invoke-<id without dashes>Phase, as steps\_workload.ps1 names it; PowerShell names ignore case.
    $function = "Invoke-$($p.id -replace '-', '')Phase"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $problems.Add("phase $($p.id) has no steps/$($p.id).ps1") }
    elseif ([IO.File]::ReadAllText($path) -notmatch "(?mi)^function $([regex]::Escape($function)) \{") { $problems.Add("steps/$($p.id).ps1 doesn't define $function") }
    if ($p.Contains('input') -and $p.input -ne 'packages' -and -not $p.Contains('effect')) { $problems.Add("phase $($p.id) takes $($p.input) but names no effect") }
}

# ---- bootstrap parameters, from bootstrap.ps1's param block
$bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $engine 'bootstrap.ps1'), [ref]$null, [ref]$null)
$parameters = [ordered]@{}
foreach ($p in $bootstrapAst.ParamBlock.Parameters) {
    $type = switch ($p.StaticType) { ([switch]) { 'switch' } ([string[]]) { 'string[]' } default { 'string' } }
    $set = $p.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'ValidateSet' }
    $pattern = $p.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'ValidatePattern' }
    $entry = [ordered]@{ type = $type }
    if ($p.DefaultValue -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $entry.default = $p.DefaultValue.Value }
    if ($set) { $entry.values = @($set.PositionalArguments | ForEach-Object { $_.Value }) }
    if ($pattern) { $entry.pattern = [string]$pattern.PositionalArguments[0].Value }
    $parameters[$p.Name.VariablePath.UserPath] = $entry
}
if (($parameters | ConvertTo-Json -Depth 5 -Compress) -cne ($d.bootstrap.parameters | ConvertTo-Json -Depth 5 -Compress)) {
    $problems.Add("bootstrap.parameters differs from bootstrap.ps1's param block; expected $($parameters | ConvertTo-Json -Depth 5 -Compress)")
}

# ---- launchers: their arguments are their workload's, and bootstrap.ps1 accepts them
function Get-LauncherArguments([string] $Path) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand -and $n.CommandElements[0].Extent.Text -eq '([scriptblock]::Create($bootstrap))' }, $true))
    if ($calls.Count -ne 1) { return $null }
    $arguments = [ordered]@{}
    $elements = $calls[0].CommandElements
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $e = $elements[$i]
        if ($e -isnot [System.Management.Automation.Language.CommandParameterAst]) { return $null }
        $next = if ($i + 1 -lt $elements.Count -and $elements[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) { $elements[++$i] } else { $null }
        if ($e.ParameterName -eq 'Ref') { continue }
        $arguments[$e.ParameterName] = if ($null -eq $next) { $true } elseif ($next -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $next.Value } else { $null }
    }
    return $arguments
}
# The bootstrap's own argument rules: its Assert-DevConfigBootstrapArguments, loaded from bootstrap.ps1's text without
# running the bootstrap.
$assert = @($bootstrapAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-DevConfigBootstrapArguments' }, $true))
if ($assert.Count -ne 1) { throw 'bootstrap.ps1 defines no Assert-DevConfigBootstrapArguments to check launchers with.' }
. ([scriptblock]::Create($assert[0].Extent.Text))
$listed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$devconfigIds = @($d.workloads | Where-Object { $_.kind -eq 'devconfig' } | ForEach-Object { $_.id })
$scenarioIds = @($d.workloads | Where-Object { $_.kind -eq 'ai-scenario' } | ForEach-Object { $_.id })
foreach ($w in $d.workloads) {
    $launchers = @($(if ($w.Contains('launchers')) { $w.launchers }))
    foreach ($r in @($(if ($w.Contains('runtimes')) { $w.runtimes }))) { $launchers += @($r.launchers) }
    foreach ($l in $launchers) {
        $label = "workload $($w.id) launcher $($l.path)"
        [void]$listed.Add($l.path)
        $path = Join-Path $RepoRoot "src\$($l.path)"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $problems.Add("$label doesn't exist"); continue }
        $actual = Get-LauncherArguments $path
        if ($null -eq $actual) { $problems.Add("$label doesn't call the bootstrap with literal arguments"); continue }
        if (($actual | ConvertTo-Json -Compress) -cne ($l.arguments | ConvertTo-Json -Compress)) {
            $problems.Add("$label passes $($actual | ConvertTo-Json -Compress), not the $($l.arguments | ConvertTo-Json -Compress) definitions.json lists")
        }
        foreach ($k in $l.arguments.Keys) {
            $p = $parameters[$k]
            if (-not $p) { $problems.Add("$label passes -$k, which bootstrap.ps1 doesn't take"); continue }
            $v = $l.arguments[$k]
            if ($p.type -eq 'switch') { if ($v -isnot [bool]) { $problems.Add("$label passes a value to switch -$k") }; continue }
            if ($p.Contains('values') -and @($p.values) -cnotcontains $v) { $problems.Add("$label passes -$k $v; bootstrap.ps1 takes $(@($p.values) -join ', ')") }
            if ($p.Contains('pattern') -and $v -cnotmatch $p.pattern) { $problems.Add("$label passes -$k $v, which bootstrap.ps1's pattern rejects") }
        }
        $launcherArgs = $l.arguments
        try {
            Assert-DevConfigBootstrapArguments -Bound $launcherArgs
        } catch {
            $problems.Add("$label passes arguments bootstrap.ps1 rejects: $($_.Exception.Message)")
        }
        if ($w.kind -eq 'devconfig') {
            $id = if ($launcherArgs.Contains('Workload')) { $launcherArgs.Workload } else { 'devconfig' }
            if ($id -ne $w.id) { $problems.Add("$label runs workload $id, not $($w.id)") }
            $action = if ($launcherArgs.Contains('Action')) { $launcherArgs.Action } else { $parameters.Action.default }
            if (@($w.actions) -notcontains $action) { $problems.Add("$label runs -Action $action; $($w.id) supports $(@($w.actions) -join ', ')") }
        } elseif ($w.kind -eq 'ai-scenario') {
            if (-not $launcherArgs.Contains('Scenario') -or $launcherArgs.Scenario -ne $w.id) { $problems.Add("$label runs scenario $(if ($launcherArgs.Contains('Scenario')) { $launcherArgs.Scenario } else { '(none)' }), not $($w.id)") }
        }
    }
}
$launcherFiles = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src\Workloads') -Recurse -Filter 'setup.ps1' -File |
        Where-Object { $_.FullName -notlike '*\_common\*' }) + @(Get-ChildItem -LiteralPath $engine -Filter 'setup-*.ps1' -File) + @(Get-Item -LiteralPath (Join-Path $engine 'uninstall.ps1'))
foreach ($f in $launcherFiles) {
    $relative = [IO.Path]::GetRelativePath((Join-Path $RepoRoot 'src'), $f.FullName).Replace('\', '/')
    if (-not $listed.Contains($relative)) { $problems.Add("launcher src/$relative isn't listed by any workload in definitions.json") }
}

if ($problems.Count -gt 0) {
    throw "Definitions check failed:`n - $($problems -join "`n - ")"
}

# ---- derived outputs: the pinned digest and the generated docs tables
function Get-CanonicalSha256([byte[]] $Bytes) {
    $text = [Text.Encoding]::UTF8.GetString($Bytes).Replace("`r`n", "`n")
    return ([BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))).Replace('-', '').ToLowerInvariant()
}
$stale = [System.Collections.Generic.List[string]]::new()
$writes = [ordered]@{}

$digest = Get-CanonicalSha256 ([IO.File]::ReadAllBytes($definitionsPath))
$pinText = [IO.File]::ReadAllText($pinPath)
$newPin = [regex]::Replace($pinText, "(?m)^\`$Script:DevConfigDefinitionsSha256 = '[0-9a-f]{64}'", "`$Script:DevConfigDefinitionsSha256 = '$digest'")
if ($newPin -notmatch [regex]::Escape($digest)) { throw "steps/_definitions.ps1 has no `$Script:DevConfigDefinitionsSha256 line to update." }
if ($newPin -cne $pinText) { $stale.Add('src/windows-dev-config/steps/_definitions.ps1 (digest)'); $writes[$pinPath] = $newPin }

function Format-Cell([string] $Text) { return $Text.Replace('|', '\|') }
function Format-Ids($package) {
    return (@($package.ids | ForEach-Object { "``$($_.id)``" }) -join ' or ')
}
$packageByName = @{}
foreach ($p in $d.packages) { $packageByName[$p.name] = $p }
function Get-WorkloadPackages($w) { @($w.phases | Where-Object { $_.Contains('packages') } | ForEach-Object { $_.packages }) }
$devconfig = $d.workloads | Where-Object { $_.id -eq 'devconfig' }
$devconfigPackages = @(Get-WorkloadPackages $devconfig)
$engineWorkloads = @($d.workloads | Where-Object { $_.kind -eq 'devconfig' -and $_.id -ne 'devconfig' })
$workloadOnly = @($d.packages | Where-Object {
        $name = $_.name
        $devconfigPackages -notcontains $name -and @($engineWorkloads | Where-Object { (Get-WorkloadPackages $_) -contains $name }).Count -gt 0
    })
function Get-PackageTable($packages) {
    @('| Package | winget id |', '| --- | --- |') + @($packages | ForEach-Object {
            $name = if ($_.Contains('displayName') -and $_.displayName) { $_.displayName } else { $_.name }
            # The runtime version comes from the package's own operation, so the docs can't fall behind it.
            $runtime = @($(if ($_.Contains('operations')) { $_.operations | Where-Object { $_.kind -eq 'python-runtime' } }))
            if ($runtime.Count) { $name = "$name, with Python $($runtime[0].inputs.version)" }
            "| $(Format-Cell $name) | $(Format-Ids $_) |"
        })
}
function Get-RunTable($rows) {
    @('| Workload | What you get | Run |', '| --- | --- | --- |') + @($rows | ForEach-Object {
            "| $(Format-Cell $_.title) | $(Format-Cell $_.description) | ``$(Format-Cell $_.launchers[0].oneLiner)`` |"
        })
}
$localAi = $d.workloads | Where-Object { $_.id -eq 'local-ai' }
$tables = @{
    'packages'          = Get-PackageTable @($devconfigPackages | ForEach-Object { $packageByName[$_] })
    'workloads'         = @('| Workload | Installs | Run |', '| --- | --- | --- |') + @($engineWorkloads | ForEach-Object {
            "| $(Format-Cell $_.title) | $(Format-Cell $_.description) | ``$(Format-Cell $_.launchers[0].oneLiner)`` |"
        })
    'workload-packages' = Get-PackageTable $workloadOnly
    'ai-quick-start'    = Get-RunTable (@($localAi) + @($localAi.runtimes))
    'ai-workloads'      = Get-RunTable @($d.workloads | Where-Object { $_.kind -eq 'ai-scenario' -and $_.id -ne 'local-ai' })
}
$docs = @{ 'README.md' = @('packages'); 'workloads.md' = @('workloads', 'workload-packages'); 'ai-workloads.md' = @('ai-quick-start', 'ai-workloads') }
foreach ($doc in $docs.Keys) {
    $path = Join-Path $engine $doc
    $original = [IO.File]::ReadAllText($path)
    $content = $original
    foreach ($name in $docs[$doc]) {
        $pattern = "(?s)(<!-- generated from definitions.json: $name -->\r?\n).*?(\r?\n<!-- end generated -->)"
        if ($content -notmatch $pattern) { throw "src/windows-dev-config/$doc has no generated '$name' table markers." }
        $nl = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
        $content = [regex]::Replace($content, $pattern, { param($m) $m.Groups[1].Value + ($tables[$name] -join $nl) + $m.Groups[2].Value })
    }
    if ($content -cne $original) { $stale.Add("src/windows-dev-config/$doc (generated tables)"); $writes[$path] = $content }
}

$summary = "$(@($d.packages).Count) packages, $(@($d.phases).Count) phases, $(@($d.workloads).Count) workloads, schemaVersion $($d.schemaVersion)"
if ($Check) {
    if ($stale.Count -gt 0) {
        throw "Definitions outputs are out of date: $($stale -join ', '). Run: pwsh -NoProfile -File src/tools/generate-catalog.ps1"
    }
    Write-Host "DEFINITIONS_OK: $summary"
    return
}
foreach ($path in $writes.Keys) { [IO.File]::WriteAllText($path, $writes[$path]) }
Write-Host "Checked definitions.json ($summary); updated $(if ($stale.Count) { $stale -join ', ' } else { 'nothing' })."
