#Requires -Version 7.4
# Checks definitions.json, the declarative source of truth, and the tool that keeps what's derived from it in step.
# Each of the review's examples is a case: what the scripts do follows the definitions, and nothing else changes them.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$tool = Join-Path $repoRoot 'src\tools\generate-catalog.ps1'
$engine = Join-Path $repoRoot 'src\windows-dev-config'
$stepsDir = Join-Path $engine 'steps'
$schemaPath = Join-Path $repoRoot 'catalog\definitions.schema.json'
$definitionsPath = Join-Path $engine 'definitions.json'
$definitionsText = [IO.File]::ReadAllText($definitionsPath)

foreach ($helper in Get-ChildItem -LiteralPath $stepsDir -Filter '_*.ps1' | Where-Object Name -ne '_resume-wrapper.ps1') { . $helper.FullName }
foreach ($phase in (Get-DevConfigDefinitions)['phases']) { . (Join-Path $stepsDir "$($phase['id']).ps1") }
$orchestrator = Join-Path $engine 'dev-config.ps1'

function Test-Schema([string] $Json) { Test-Json -Json $Json -SchemaFile $schemaPath -ErrorAction SilentlyContinue }
function Edit-Definitions([scriptblock] $Change) {
    $copy = $definitionsText | ConvertFrom-Json -AsHashtable
    & $Change $copy
    return $copy
}
# Runs with an edited copy of the definitions, as if definitions.json said that.
function Use-Definitions([System.Collections.IDictionary] $Definitions, [scriptblock] $Action) {
    $saved = $Script:DevConfigDefinitions
    $Script:DevConfigDefinitions = ConvertTo-DevConfigDefinitionValue ($Definitions | ConvertTo-Json -Depth 32 | ConvertFrom-Json)
    try { & $Action } finally { $Script:DevConfigDefinitions = $saved }
}
# Runs a phase function and returns the operations it hands Invoke-DevConfigSteps, without running them.
function Get-PhaseOperations([string] $Phase, [string] $Action, [hashtable] $Parameters = @{}) {
    $Script:DevConfigAction = $Action
    $Script:DevConfigPhaseName = $Phase
    $Script:Captured = $null
    function Invoke-DevConfigSteps {
        param([AllowEmptyCollection()] [object[]] $Steps, [AllowEmptyCollection()] [string[]] $Packages = @())
        $Script:Captured = $Steps
    }
    function Test-DevConfigStepsToRun { $false }
    try { & (Get-DevConfigPhaseFunctionName -Id $Phase) @Parameters } finally { $Script:DevConfigAction = 'Full'; $Script:DevConfigPhaseName = '' }
    return @($Script:Captured)
}
# The steps the definitions build from a phase's operations, in the order they would run.
function Get-ResolvedSteps([string] $Phase, [string] $Action, [object[]] $Operations, [string[]] $Packages = @(), [string[]] $Steps) {
    $Script:DevConfigAction = $Action
    $Script:DevConfigPhaseName = $Phase
    $Script:DevConfigPhaseSteps = $Steps
    try { return @(Resolve-DevConfigPlanSteps -Operations $Operations -Packages $Packages) } finally {
        $Script:DevConfigAction = 'Full'; $Script:DevConfigPhaseName = ''; $Script:DevConfigPhaseSteps = $null
    }
}
function Get-PlanIds([string] $Workload, [string] $Action, [string] $Orchestrator = $orchestrator) {
    @(Get-DevConfigWorkloadPlan -Workload $Workload -Actions $Action -OrchestratorPath $Orchestrator | ForEach-Object Id)
}
# What a workload's plan should be, worked out from definitions.json alone, written separately from the runner's
# planner so a phase that skips, adds, or reorders work shows up as a difference.
function Get-ExpectedPlanIds([string] $Workload, [string] $Action) {
    $d = Get-DevConfigDefinitions
    $has = { param($record) @($record['actions']) -contains $Action }
    foreach ($phase in @((Get-DevConfigWorkload -Workload $Workload -Action $Action)['Phases'])) {
        $id = $phase['Id']
        $definition = @($d['phases'] | Where-Object { $_['id'] -eq $id })[0]
        if ($definition['input'] -eq 'packages') {
            $packages = @(foreach ($name in $phase['Parameters']['Packages']) { @($d['packages'] | Where-Object { $_['name'] -eq $name })[0] })
            $extras = { param($p) @($(if ($p.Contains('operations')) { $p['operations'] })) + @($(if ($p.Contains('settings')) { $p['settings'] })) | Where-Object { & $has $_ } }
            if ($Action -ne 'Uninstall') {
                foreach ($p in $packages) { "packages/$($p['name'])"; foreach ($e in @(& $extras $p)) { "packages/$($e['name'])" } }
                continue
            }
            foreach ($p in $packages) { $e = @(& $extras $p); for ($i = $e.Count - 1; $i -ge 0; $i--) { "packages/$($e[$i]['name'])" } }
            $removed = @($packages | Where-Object { -not ($_['uninstall'].Contains('keep') -and $_['uninstall']['keep']) })
            $orders = @($removed | ForEach-Object { if ($_['uninstall'].Contains('order')) { [int]$_['uninstall']['order'] } else { 0 } } | Sort-Object -Unique)
            foreach ($order in $orders) {
                foreach ($p in $removed) { if ($(if ($p['uninstall'].Contains('order')) { [int]$p['uninstall']['order'] } else { 0 }) -eq $order) { "packages/$($p['name'])" } }
            }
            continue
        }
        $items = @($definition['items'] | Where-Object { (& $has $_) -and (-not $phase['Steps'] -or @($phase['Steps']) -contains $_['name']) })
        if ($Action -ne 'Uninstall') { foreach ($item in $items) { "$id/$($item['name'])" }; continue }
        for ($i = $items.Count - 1; $i -ge 0; $i--) {
            $item = $items[$i]
            if ($item['kind'] -eq 'registry') { "$id/$($item['name'])"; continue }
            $settings = @($(if ($item.Contains('settings')) { $item['settings'] }))
            for ($j = $settings.Count - 1; $j -ge 0; $j--) { "$id/$($settings[$j]['name'])" }
            if ($item.Contains('uninstallDescription')) { "$id/$($item['name'])" }
        }
    }
}
function Assert-PlanMatches([string] $Workload, [string] $Action, [string] $Message) {
    $actual = (Get-PlanIds -Workload $Workload -Action $Action) -join ' '
    $expected = (@(Get-ExpectedPlanIds -Workload $Workload -Action $Action)) -join ' '
    Assert-Equal $actual $expected $Message
}
$scratch = Join-Path ([IO.Path]::GetTempPath()) "definitions-unit-$PID"
$null = New-Item -ItemType Directory -Path $scratch -Force
try {
    # ---- the committed definitions are valid, pinned, and the docs are current
    & $tool -Check 6>$null
    Assert-True (Test-Schema $definitionsText) 'definitions.json matches the published schema'
    Assert-True (-not $definitionsText.Contains("`r")) 'definitions.json uses LF line endings'
    $definitions = Get-DevConfigDefinitions
    Assert-Equal $definitions['schemaVersion'] '1.0' 'schemaVersion is major.minor'
    foreach ($id in 'registry-system/Sudo', 'registry-explorer/ShowFileExtensions', 'terminal/Ps7DefaultProfile', 'wsl/WslUbuntu',
        'prerequisites/PowerShell7', 'registry-taskbar-search/QuietHoursProfile', 'fonts/CascadiaDefaultFont') {
        $phase, $name = $id -split '/'
        Assert-True (@((Get-DevConfigPhaseDefinition -Id $phase)['items'] | Where-Object { $_['name'] -eq $name }).Count -eq 1) "definitions list item $id"
    }

    # ---- the plan: every workload and action runs exactly the operations the definitions list, in their order
    foreach ($workload in @($definitions['workloads'] | Where-Object { $_['kind'] -eq 'devconfig' })) {
        foreach ($action in $workload['actions']) {
            Assert-PlanMatches $workload['id'] $action "$($workload['id']) $action runs what the definitions list, in order"
        }
    }

    # ---- review example 1: the Python version lives in the package's operation, and nothing else restates it
    $python = @($definitions['packages'] | Where-Object { $_['name'] -eq 'Python' })[0]
    $runtime = @($python['operations'] | Where-Object { $_['kind'] -eq 'python-runtime' })[0]
    Assert-True (-not (@($definitions['workloads'] | Where-Object { $_['id'] -eq 'python' })[0]['description'] -match '\d+\.\d+')) 'the Python workload description names no version'
    Assert-True ([IO.File]::ReadAllText((Join-Path $engine 'README.md')).Contains("with Python $($runtime['inputs']['version'])")) 'the docs show the version the operation installs'
    $python315 = Edit-Definitions { param($d) @(($d.packages | Where-Object name -eq 'Python').operations | Where-Object kind -eq 'python-runtime')[0].inputs.version = '3.15' }
    Use-Definitions $python315 {
        $steps = @(Get-ResolvedSteps -Phase 'packages' -Action 'Full' -Operations (Get-PhaseOperations -Phase 'packages' -Action 'Full' -Parameters @{ Packages = @('Python') }) -Packages @('Python'))
        $step = @($steps | Where-Object { $_.Name -eq $runtime['name'] })
        Assert-True ($step.Count -eq 1 -and @($step[0].ArgumentList) -contains '3.15') 'changing the version in the definitions changes what installs'
    }

    # ---- review example 2: a phase can't decide by action on its own, however it branches
    # (covered below with a lone switch in a copy of the tree; the plan check catches it, not a pattern match)

    # ---- review example 3: a package's settings follow their declared actions
    $aot = Edit-Definitions { param($d) @(($d.packages | Where-Object name -eq 'PowerToys').settings)[0].actions = @('Full') }
    Use-Definitions $aot {
        foreach ($action in 'Full', 'Partial', 'Uninstall') {
            $ids = @(Get-DevConfigPhasePlan -Phase 'packages' -Action $action -Packages @('PowerToys') | ForEach-Object Id)
            Assert-Equal ($ids -contains 'packages/PowerToysAOT') ($action -eq 'Full') "PowerToysAOT declared for Full only runs for $action only if Full"
        }
    }

    # ---- review example 4: the definitions set the order, and an operation implemented twice fails
    $registryOps = @(Get-PhaseOperations -Phase 'registry-system' -Action 'Full')
    $reordered = Edit-Definitions { param($d) $p = $d.phases | Where-Object id -eq 'registry-system'; $p.items = @($p.items[3], $p.items[2], $p.items[1], $p.items[0]) }
    Use-Definitions $reordered {
        $names = @(Get-ResolvedSteps -Phase 'registry-system' -Action 'Full' -Operations $registryOps | ForEach-Object Name) -join ','
        Assert-Equal $names 'RemoteDesktop,LongPaths,DeveloperMode,Sudo' 'reordering the items in the definitions reorders the run'
    }
    $copilotOps = @(Get-PhaseOperations -Phase 'copilot' -Action 'Full')
    Assert-ThrowsLike { Get-ResolvedSteps -Phase 'copilot' -Action 'Full' -Operations ($copilotOps + $copilotOps[0]) } "*implements $($copilotOps[0].Name) more than once*" 'an operation implemented twice fails'
    $surprise = New-DevConfigOperation -Name 'Surprise' -Install (New-DevConfigStep -Name 'Surprise' -Check { $true } -Apply { })
    Assert-ThrowsLike { Get-ResolvedSteps -Phase 'copilot' -Action 'Full' -Operations ($copilotOps + $surprise) } "*implements Surprise, which the definitions don't declare*" 'an undeclared operation fails'
    Assert-ThrowsLike { Get-ResolvedSteps -Phase 'copilot' -Action 'Full' -Operations @($copilotOps | Select-Object -Skip 1) } "*doesn't implement the install side of $($copilotOps[0].Name)*" 'a declared operation left out fails'

    # ---- review example 5: a workload's steps name items, so they select the same item for every action
    $longPaths = Edit-Definitions { param($d) $w = $d.workloads | Where-Object id -eq 'winui'; $w.actions = @('Full', 'Uninstall'); ($w.phases | Where-Object phase -eq 'registry-system').steps = @('LongPaths') }
    Use-Definitions $longPaths {
        foreach ($action in 'Full', 'Uninstall') {
            $ids = @(Get-PlanIds -Workload winui -Action $action | Where-Object { $_ -like 'registry-system/*' })
            Assert-Equal ($ids -join ',') 'registry-system/LongPaths' "steps LongPaths runs LongPaths for $action"
        }
        $skipIds = @(Get-DevConfigWorkloadSkipIds -Workload winui -Actions 'Full', 'Uninstall' -OrchestratorPath $orchestrator)
        Assert-True ($skipIds -contains 'registry-system/LongPaths' -and $skipIds -contains 'Microsoft.PowerShell') 'and -Skip lists its ids, including WinGet ids, for both'
    }
    $unknownStep = Edit-Definitions { param($d) $w = $d.workloads | Where-Object id -eq 'winui'; $w.actions = @('Full', 'Uninstall'); ($w.phases | Where-Object phase -eq 'registry-system').steps = @('LongPathsReset') }
    Use-Definitions $unknownStep { Assert-ThrowsLike { Get-PlanIds -Workload winui -Action Uninstall } '*has no item named LongPathsReset*' 'a step name that is not an item fails' }

    # ---- review example 6: every -Skip id is declared in the definitions, or is a package's WinGet id
    $declared = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $definitions['phases']) {
        foreach ($item in @($(if ($p.Contains('items')) { $p['items'] }))) {
            [void]$declared.Add("$($p['id'])/$($item['name'])")
            foreach ($s in @($(if ($item.Contains('settings')) { $item['settings'] }))) { [void]$declared.Add("$($p['id'])/$($s['name'])") }
        }
    }
    foreach ($p in $definitions['packages']) {
        foreach ($name in @($p['name']) + @($(if ($p.Contains('operations')) { $p['operations'].name })) + @($(if ($p.Contains('settings')) { $p['settings'].name }))) { [void]$declared.Add("packages/$name") }
        foreach ($id in @($p['ids'].id) + @($(if ($p.Contains('skipIds')) { $p['skipIds'] }))) { [void]$declared.Add($id) }
    }
    foreach ($id in 'packages/PythonRuntime', 'packages/NvmPathVariables') { Assert-True $declared.Contains($id) "$id is declared" }
    foreach ($workload in @($definitions['workloads'] | Where-Object { $_['kind'] -eq 'devconfig' })) {
        $undeclared = @(Get-DevConfigWorkloadSkipIds -Workload $workload['id'] -Actions $workload['actions'] -OrchestratorPath $orchestrator | Where-Object { -not $declared.Contains($_) })
        Assert-Equal ($undeclared -join ',') '' "every -Skip id of $($workload['id']) is declared"
    }

    # ---- review example 7: launchers are checked by the bootstrap's own argument rules
    $bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $engine 'bootstrap.ps1'), [ref]$null, [ref]$null)
    . ([scriptblock]::Create(@($bootstrapAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-DevConfigBootstrapArguments' }, $true))[0].Extent.Text))
    foreach ($bad in @(@{ Scenario = 'cuda'; AiRuntime = 'Ollama' }, @{ Scenario = 'cuda'; NoRestart = $true }, @{ Workload = 'go'; AiBackend = 'CPU' })) {
        Assert-ThrowsLike { Assert-DevConfigBootstrapArguments -Bound $bad } '*' "bootstrap rejects $($bad | ConvertTo-Json -Compress)"
    }

    # ---- a package's install intent is data: one that updates itself is done at any installed version
    $vs = @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'VisualStudioCommunity' })[0]
    Assert-True ($vs.ContainsKey('AnyVersion') -and $vs.AnyVersion) 'install-if-missing means any installed version counts'
    $upgrade = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'VisualStudioCommunity').install.intent = 'install-or-upgrade' }
    Use-Definitions $upgrade { Assert-True (-not @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'VisualStudioCommunity' })[0].ContainsKey('AnyVersion')) 'and install-or-upgrade asks for the current version' }

    # ---- which settings Partial applies is data, so refactoring the phase can't change it
    $partial = @(Get-ResolvedSteps -Phase 'registry-system' -Action 'Partial' -Operations $registryOps)
    Assert-Equal (($partial | ForEach-Object Name) -join ',') 'LongPaths' 'Partial applies only LongPaths, as the definitions say'
    # ---- examples that need a copy of the tree: launchers, phase files, and generated docs
    $tree = Join-Path $scratch 'tree'
    foreach ($dir in 'src\windows-dev-config', 'src\Workloads', 'catalog') {
        $null = New-Item -ItemType Directory -Path (Join-Path $tree (Split-Path $dir -Parent)) -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot $dir) -Destination (Join-Path $tree $dir) -Recurse
    }
    & $tool -RepoRoot $tree -Check 6>$null
    $cases = @(
        @{ File = 'src\Workloads\go\setup.ps1'; From = '-Workload go '; To = '-Workload java '; Error = '*passes*"Workload":"java"*not the*'; Name = 'a Go launcher that installs Java' }
        @{ File = 'src\Workloads\go\setup.ps1'; From = '-Action Full'; To = '-Action Partial'; Error = '*passes*"Action":"Partial"*'; Name = 'a Go launcher that runs Partial' }
        @{ File = 'src\windows-dev-config\definitions.json'; From = '"arguments": {
            "Workload": "go",
            "Action": "Full"'; To = '"arguments": {
            "Workload": "go",
            "Action": "Partial"'; Error = '*runs -Action Partial; go supports Full*'; Name = 'a Go workload whose launcher runs Partial' }
        @{ File = 'src\windows-dev-config\definitions.json'; From = '"Scenario": "cuda"'; To = '"Scenario": "cuda",
            "NoRestart": true'; Error = '*arguments bootstrap.ps1 rejects: -NoRestart applies to workstation setup*'; Name = 'a CUDA launcher that passes -NoRestart' }
        @{ File = 'src\windows-dev-config\ai-workloads.md'; From = '| Local AI + Ollama | Local AI + Ollama and a small test model | `irm https://aka.ms/devconfig/local-ai/ollama/setup.ps1 \| iex` |'; To = '- Local AI + Ollama: `irm https://aka.ms/devconfig/local-ai/ollama/setup.ps1 | iex`'; Error = '*ai-workloads.md (generated tables)*'; Name = 'a hand-edited runtime row in the docs' }
        @{ File = 'src\windows-dev-config\definitions.json'; From = '"title": "Local AI + Ollama"'; To = '"title": "Local AI with Ollama"'; Error = '*ai-workloads.md (generated tables)*'; Name = 'a renamed runtime the docs don''t show yet' }
        @{ File = 'src\windows-dev-config\definitions.json'; From = '"value": 3,'; To = '"value": 4,'; Error = '*steps/_definitions.ps1 (digest)*'; Name = 'an edit the pinned digest doesn''t cover' }
    )
    foreach ($case in $cases) {
        $path = Join-Path $tree $case.File
        $original = [IO.File]::ReadAllText($path)
        $from = $case.From.Replace("`r`n", "`n")
        $text = $original.Replace("`r`n", "`n")
        Assert-True ($text.Contains($from)) "test setup found the text to change in $($case.File)"
        $changed = $text.Replace($from, $case.To.Replace("`r`n", "`n"))
        if ($original.Contains("`r`n")) { $changed = $changed.Replace("`n", "`r`n") }
        [IO.File]::WriteAllText($path, $changed)
        try {
            Assert-ThrowsLike { & $tool -RepoRoot $tree -Check 6>$null } $case.Error "$($case.Name) fails the check"
        } finally {
            [IO.File]::WriteAllText($path, $original)
        }
    }
    # Review example 2: a lone switch that returns early for one action. No pattern catches every way to branch, so
    # the plan check does: the phase no longer runs what the definitions list.
    $copilot = Join-Path $tree 'src\windows-dev-config\steps\copilot.ps1'
    $copilotText = [IO.File]::ReadAllText($copilot)
    $at = $copilotText.IndexOf('    Invoke-DevConfigSteps')
    Assert-True ($at -gt 0) 'test setup found the copilot phase call'
    [IO.File]::WriteAllText($copilot, $copilotText.Insert($at, "    switch (`$Script:DevConfigAction) { 'Full' { return } }`r`n"))
    $treeOrchestrator = Join-Path $tree 'src\windows-dev-config\dev-config.ps1'
    $branched = (Get-PlanIds -Workload devconfig -Action Full -Orchestrator $treeOrchestrator) -join ' '
    Assert-True ($branched -ne ((@(Get-ExpectedPlanIds -Workload devconfig -Action Full)) -join ' ')) 'a phase that returns early for Full no longer matches the plan'
    Assert-Equal ((Get-PlanIds -Workload devconfig -Action Partial -Orchestrator $treeOrchestrator) -join ' ') ((@(Get-ExpectedPlanIds -Workload devconfig -Action Partial)) -join ' ') 'while Partial, which it leaves alone, still does'
    [IO.File]::WriteAllText($copilot, $copilotText)

    $orphan = Join-Path $tree 'src\Workloads\go\extra\setup.ps1'
    $null = New-Item -ItemType Directory -Path (Split-Path $orphan) -Force
    Copy-Item -LiteralPath (Join-Path $tree 'src\Workloads\go\setup.ps1') -Destination $orphan
    Assert-ThrowsLike { & $tool -RepoRoot $tree -Check 6>$null } '*src/Workloads/go/extra/setup.ps1 isn''t listed*' 'a launcher no workload lists fails the check'
    Remove-Item -LiteralPath (Split-Path $orphan) -Recurse -Force

    # ---- example: conditions are machine facts, evaluated the same way by the scripts and any consumer
    function Get-DevConfigMachineFact { param([string] $Name) if ($Name -eq 'edition') { 'server' } else { 'ARM64' } }
    try {
        Assert-Equal (Get-DevConfigWorkload -Workload winui -Action Full).MinimumOSVersion '10.0.17763' 'a server edition gets the default minimum'
        Assert-Equal @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'VCRedist' })[0].Id 'Microsoft.VCRedist.2015+.arm64' 'an ARM64 machine gets the ARM64 id'
        $rustVs = @((Get-DevConfigWorkload -Workload rust -Action Full).Phases | Where-Object { $_.File -eq 'visual-studio.ps1' })[0]
        Assert-True (@($rustVs.Parameters.Components) -contains 'Microsoft.VisualStudio.Component.VC.Tools.ARM64') 'and the ARM64 MSVC tools for Rust'
    } finally { Remove-Item Function:\Get-DevConfigMachineFact; . (Join-Path $stepsDir '_definitions.ps1') }
    foreach ($bad in @('"$isClient"', '{ "architecture": "x86" }', '{ "architecture": "ARM64", "edition": "client" }')) {
        $json = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'VCRedist').ids[0].when = ($bad | ConvertFrom-Json -AsHashtable) }
        Assert-True (-not (Test-Schema ($json | ConvertTo-Json -Depth 32))) "the condition $bad is rejected"
    }

    # ---- detection hints are display data, so the schema only admits plain names and rooted paths
    Assert-True (@($definitions['packages'] | ForEach-Object { $_['ids'] } | Where-Object { -not $_.Contains('detect') }).Count -eq 0) 'every package id declares its detection hints, or {}'
    $hints = @(
        @{ Detect = '{ "commands": ["tools\\git.exe"] }'; Name = 'a command with a path' }
        @{ Detect = '{ "commands": ["git"] }'; Name = 'a command without an extension' }
        @{ Detect = '{ "paths": ["%ProgramFiles%\\..\\Windows"] }'; Name = 'a path that climbs out' }
        @{ Detect = '{ "paths": ["C:\\Program Files\\Git"] }'; Name = 'a path not rooted at a %VAR%' }
        @{ Detect = '{ "arpDisplayName": "Git", "arpDisplayNamePrefix": "Git" }'; Name = 'an exact and a prefix name together' }
    )
    foreach ($hint in $hints) {
        $json = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'Git').ids[0].detect = ($hint.Detect | ConvertFrom-Json -AsHashtable) }
        Assert-True (-not (Test-Schema ($json | ConvertTo-Json -Depth 32))) "$($hint.Name) is rejected"
    }

    # ---- versioning: a newer minor adds and is accepted; a newer major, or a tampered file, is refused
    $minor = Edit-Definitions { param($d) $d.schemaVersion = '1.7'; ($d.packages | Where-Object name -eq 'Git').futureHint = 'added in 1.7' }
    Assert-True (Test-Schema ($minor | ConvertTo-Json -Depth 32)) 'a 1.x minor with a property this schema lacks is accepted'
    $major = Edit-Definitions { param($d) $d.schemaVersion = '2.0' }
    Assert-True (-not (Test-Schema ($major | ConvertTo-Json -Depth 32))) 'a 2.x major is rejected by the 1.x schema'
    $copyPath = Join-Path $scratch 'definitions.json'
    $savedPin = $Script:DevConfigDefinitionsSha256
    try {
        [IO.File]::WriteAllText($copyPath, ($major | ConvertTo-Json -Depth 32))
        $Script:DevConfigDefinitionsSha256 = Get-DevConfigCanonicalSha256 -Bytes ([IO.File]::ReadAllBytes($copyPath))
        Assert-ThrowsLike { Get-DevConfigDefinitions -Path $copyPath } "*schemaVersion '2.0'*major version 1*" 'the scripts refuse a newer major'
        [IO.File]::WriteAllText($copyPath, ($minor | ConvertTo-Json -Depth 32))
        $Script:DevConfigDefinitionsSha256 = Get-DevConfigCanonicalSha256 -Bytes ([IO.File]::ReadAllBytes($copyPath))
        Assert-Equal (Get-DevConfigDefinitions -Path $copyPath)['schemaVersion'] '1.7' 'and read a newer minor'
        [IO.File]::WriteAllText($copyPath, $definitionsText.Replace('Enable Sudo in inline mode', 'Enable Sudo'))
        $Script:DevConfigDefinitionsSha256 = $savedPin
        Assert-ThrowsLike { Get-DevConfigDefinitions -Path $copyPath } "*don't match the digest*" 'a file that differs from the pinned digest is refused before it is read'
        [IO.File]::WriteAllText($copyPath, $definitionsText.Replace("`n", "`r`n"))
        Assert-Equal (Get-DevConfigDefinitions -Path $copyPath)['schemaVersion'] '1.0' 'CRLF line endings hash the same'
    } finally { $Script:DevConfigDefinitionsSha256 = $savedPin }
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "UNIT_OK: definitions ($script:AssertionCount assertions)"
& (Join-Path $PSScriptRoot 'registry-operation-checks.ps1')
