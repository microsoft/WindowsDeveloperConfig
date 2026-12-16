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

foreach ($helper in @('_console', '_step-runner', '_registry', '_environment', '_retry', '_winget', '_definitions', '_workload')) {
    . (Join-Path $stepsDir "$helper.ps1")
}
foreach ($phase in @('registry-system', 'packages')) { . (Join-Path $stepsDir "$phase.ps1") }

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
# Captures the step list Invoke-DevConfigSteps receives after the definitions pick them.
function Get-SelectedSteps([string] $Phase, [string] $Action, [hashtable] $Parameters = @{}, [string[]] $Steps) {
    $Script:DevConfigAction = $Action
    $Script:DevConfigPhaseName = $Phase
    $Script:DevConfigPhaseSteps = $Steps
    $Script:Selected = $null
    function Invoke-DevConfigSteps {
        param([AllowEmptyCollection()] [object[]] $Steps)
        $chosen = @(Select-DevConfigDefinedSteps -Steps $Steps)
        if ($Script:DevConfigPhaseSteps) { $chosen = @($chosen | Where-Object { $Script:DevConfigPhaseSteps -contains $_.Name }) }
        $Script:Selected = $chosen
    }
    function Test-DevConfigStepsToRun { $false }
    try {
        & ((Get-DevConfigPhaseDefinition -Id $Phase)['function']) @Parameters
    } finally {
        $Script:DevConfigAction = 'Full'
        $Script:DevConfigPhaseName = ''
        $Script:DevConfigPhaseSteps = $null
    }
    return @($Script:Selected)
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
        'prerequisites/PowerShell7', 'terminal/TerminalReset', 'registry-taskbar-search/QuietHoursProfile', 'fonts/CascadiaDefaultFont') {
        $phase, $name = $id -split '/'
        Assert-True (@((Get-DevConfigPhaseDefinition -Id $phase)['items'] | Where-Object { $_['name'] -eq $name }).Count -eq 1) "definitions list item $id"
    }

    # ---- example: the steps a workload selects, and the extensions it installs, are in the definitions
    $winui = Get-DevConfigWorkload -Workload winui -Action Full
    $winuiSystem = @($winui.Phases | Where-Object { $_.File -eq 'registry-system.ps1' })[0]
    Assert-Equal ($winuiSystem.Steps -join ',') 'DeveloperMode' 'WinUI selects Developer Mode'
    $longPaths = Edit-Definitions { param($d) (($d.workloads | Where-Object id -eq 'winui').phases | Where-Object phase -eq 'registry-system').steps = @('LongPaths') }
    Assert-True (-not (($longPaths | ConvertTo-Json -Depth 32) -ceq ($definitionsText | ConvertFrom-Json -AsHashtable | ConvertTo-Json -Depth 32))) 'selecting LongPaths instead changes the definitions'
    Use-Definitions $longPaths {
        $phase = @((Get-DevConfigWorkload -Workload winui -Action Full).Phases | Where-Object { $_.File -eq 'registry-system.ps1' })[0]
        $chosen = @(Get-SelectedSteps -Phase 'registry-system' -Action 'Full' -Steps $phase.Steps)
        Assert-Equal (($chosen | ForEach-Object Name) -join ',') 'LongPaths' 'and is what the phase runs'
    }
    foreach ($w in 'powershell', 'sql') {
        $vscode = @((Get-DevConfigWorkload -Workload $w -Action Full).Phases | Where-Object { $_.File -eq 'vscode-extensions.ps1' })
        Assert-True ($vscode.Count -eq 1 -and @($vscode[0].Parameters.Extensions).Count -gt 0) "the $w workload's VS Code extensions come from the definitions"
    }

    # ---- example: a package's version and its own install and cleanup operations are in the definitions
    $python315 = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'Python').install.runtime.version = '3.15' }
    Use-Definitions $python315 {
        $python = @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'Python' })[0]
        Assert-Equal $python.PythonVersion '3.15' 'Python 3.15 in the definitions is what the catalog installs'
        $install = @(Get-SelectedSteps -Phase 'packages' -Action 'Full' -Parameters @{ Packages = @('Python') })
        Assert-True (@($install | Where-Object { $_.Name -eq 'PythonRuntime' -and $_.Description -eq 'pymanager install 3.15' }).Count -eq 1) 'and the runtime step installs 3.15'
        $cleanup = @(Get-SelectedSteps -Phase 'packages' -Action 'Uninstall' -Parameters @{ Packages = @('Python') })
        Assert-True (@($cleanup | Where-Object { $_.Name -eq 'PythonCleanup' }).Count -eq 1) "the package's cleanup operation is what Uninstall runs"
    }
    $unknownOperation = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'UV').uninstall.operation = 'uv-wipe' }
    Assert-True (-not (Test-Schema ($unknownOperation | ConvertTo-Json -Depth 32))) 'an operation the scripts lack is rejected by the schema'
    Use-Definitions $unknownOperation { Assert-ThrowsLike { $null = @(Get-DevConfigPackageCatalog) } "*cleanup operation 'uv-wipe'*" 'and by the scripts' }

    # ---- a package's install intent is data: one that updates itself is done at any installed version
    $vs = @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'VisualStudioCommunity' })[0]
    Assert-True ($vs.ContainsKey('AnyVersion') -and $vs.AnyVersion) 'install-if-missing means any installed version counts'
    $upgrade = Edit-Definitions { param($d) ($d.packages | Where-Object name -eq 'VisualStudioCommunity').install.intent = 'install-or-upgrade' }
    Use-Definitions $upgrade { Assert-True (-not @(Get-DevConfigPackageCatalog | Where-Object { $_.Name -eq 'VisualStudioCommunity' })[0].ContainsKey('AnyVersion')) 'and install-or-upgrade asks for the current version' }

    # ---- example: which settings Partial applies is data, so refactoring the phase can't change it
    $partial = @(Get-SelectedSteps -Phase 'registry-system' -Action 'Partial')
    Assert-Equal (($partial | ForEach-Object Name) -join ',') 'LongPaths' 'Partial applies only LongPaths, as the definitions say'
    $extra = New-DevConfigStep -Name 'Surprise' -Check { $true } -Apply { }
    $Script:DevConfigPhaseName = 'copilot'
    try {
        Assert-ThrowsLike { Select-DevConfigDefinedSteps -Steps @($extra) } "*builds Surprise, which the definitions don't list*" 'a phase that builds an undefined step fails'
        Assert-ThrowsLike { Select-DevConfigDefinedSteps -Steps @() } "*doesn't build *WinUIPlugin*, which the definitions list*" 'a phase that drops a defined step fails'
    } finally { $Script:DevConfigPhaseName = '' }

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
        @{ File = 'src\windows-dev-config\steps\registry-system.ps1'; From = '    Invoke-DevConfigSteps'; To = "    switch (`$Script:DevConfigAction) { 'Partial' { } }`r`n    if (`$Script:DevConfigAction -eq 'Partial') { }`r`n    Invoke-DevConfigSteps"; Error = '*registry-system.ps1 decides by action itself*'; Name = 'a phase that filters by action' }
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
