#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')
. (Join-Path $PSScriptRoot '..\..\tools\describe-presets.ps1')
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$generator = Join-Path $repoRoot 'src\tools\generate-catalog.ps1'
$schema = Join-Path $repoRoot 'src\catalog\presets.schema.json'
$path = Join-Path $repoRoot 'src\catalog\windows-dev-config.presets.json'
$text = [IO.File]::ReadAllText($path)
$description = $text | ConvertFrom-Json -AsHashtable

function Test-PresetSchema($Document) {
    Test-Json -Json ($Document | ConvertTo-Json -Depth 32) -SchemaFile $schema -ErrorAction SilentlyContinue
}
function Copy-Description { $text | ConvertFrom-Json -AsHashtable }

& $generator -SourcePresets -Check 3>$null 6>$null
Assert-True (Test-PresetSchema $description) 'source descriptions validate'
Assert-DevConfigPresetReferences $description
Assert-True (-not $text.Contains("`r")) 'source artifact uses LF'
$hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
Assert-Equal ([IO.File]::ReadAllText("$path.sha256")) "$hash  windows-dev-config.presets.json`n" 'source checksum matches exact artifact bytes'
Assert-True (-not $description.execution.supported) 'source metadata never claims executable signed behavior'
Assert-Equal $description.source.tree 'unsigned-source' 'source provenance is explicit'
$standard = $description.presets | Where-Object id -eq standard
$full = $description.presets | Where-Object id -eq full
Assert-True ('registry-system/LongPaths' -in $standard.itemIds) 'Standard includes long paths'
Assert-True ('registry-system/Sudo' -notin $standard.itemIds) 'Standard excludes Sudo'
Assert-True ('registry-system/Sudo' -in $full.itemIds) 'Full includes Sudo'
Assert-True ('edge' -notin $standard.groupIds) 'Standard excludes Edge phase'
Assert-Equal ($description.groups | Where-Object id -eq 'registry-taskbar-search').titleWhenStandard 'Taskbar & Start tweaks' 'action-specific phase title is preserved'
$sudo = $description.items | Where-Object id -eq 'registry-system/Sudo'
Assert-Equal $sudo.effect.value 3 'Sudo describes declared inline mode'
Assert-Equal $sudo.reset.effect.value 0 'Sudo reset is declared target, not rollback'
Assert-Equal $sudo.implications.elevation 'required' 'machine registry effect requires elevation'
$extensions = $description.items | Where-Object id -eq 'registry-explorer/ShowFileExtensions'
Assert-Equal $extensions.effect.value 0 'zero remains a desired value'
$thisPC = $description.items | Where-Object id -eq 'registry-explorer/OpenThisPC'
Assert-Equal $thisPC.reset.effect.kind 'registry.remove' 'missing reset value describes removal, not a guessed default'
$binary = $description.items | Where-Object id -eq 'registry-explorer/DetailsContainer'
Assert-Equal $binary.effect.value '01 00 00 00 02 00 00 00' 'binary bytes use documented representation'
$wsl = $description.items | Where-Object id -eq 'wsl/WslUbuntu'
Assert-Equal $wsl.effect.kind 'script.step' 'arbitrary script behavior stays opaque'
Assert-Equal $wsl.reset.status 'unknown' 'opaque cleanup is not fabricated as reversible'
Assert-True (@($description.items | Where-Object { $_.dependencies.status -ne 'unknown' }).Count -eq 0) 'phase order never invents dependencies'
Assert-True (@($description.items | Where-Object { $_.sourceUrl -notlike '*/{commit}/src/*' }).Count -eq 0) 'all source links preserve immutable revision placeholder'
Assert-Equal ($standard.requiredCapabilities -join ',') 'package.winget/2,registry.value/1,script.step/1' 'presets list the capabilities they need'

Assert-Equal $description.schemaVersion 4 'package detect hints bump the schema version'
Assert-Equal $description.capabilityVersion 3 'package.winget/2 bumps the capability version'
Assert-Equal @($description.workloads).Count 20 'every catalog workload is described'
$catalog = [IO.File]::ReadAllText((Join-Path $repoRoot 'catalog\windows-dev-config.catalog.json')) | ConvertFrom-Json -AsHashtable
# Order follows the source docs, which can move ahead of the signed catalog until the next release.
Assert-Equal ((@($description.workloads.id) | Sort-Object) -join ',') ((@($catalog.workloads | ForEach-Object { $_.id }) | Sort-Object) -join ',') 'workload identities follow the catalog'
$winui = $description.workloads | Where-Object id -eq winui
Assert-True ('registry-system/DeveloperMode' -in $winui.itemIds) 'WinUI shares the Developer Mode item'
Assert-True ('packages/VisualStudioCommunity' -in $winui.itemIds) 'WinUI shares its package item'
Assert-Equal $winui.minimumOSVersion.alternatives[0].conditionText '$isClient' 'OS conditions stay display text'
$winuiView = foreach ($phase in $winui.phases) { "$($phase.title): " + (@($description.items | Where-Object { $_.id -in $winui.itemIds -and $_.groupId -eq $phase.groupId } | Sort-Object order | ForEach-Object id) -join ',') }
Assert-Equal ($winuiView[-2..-1] -join ' | ') 'Visual Studio workloads: workloads/winui/visual-studio/VisualStudioWorkloads | WinUI templates: copilot/WinUITemplates' 'workloads render in their own phase order and titles, not global group order'
Assert-True (($description.groups | Where-Object id -eq copilot).order -lt ($description.groups | Where-Object id -eq visual-studio).order) 'global group order differs, so consumers must use workload phases'
$copy = Copy-Description
($copy.workloads | Where-Object id -eq winui).phases += @{ groupId = 'packages'; title = 'Again' }
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Duplicate phase group*' 'a workload phase group appears once so grouping is unambiguous'
$vs = $description.items | Where-Object id -eq 'workloads/rust/visual-studio/VisualStudioWorkloads'
Assert-Equal $vs.handler 'visualstudio.components/1' 'workload parameters get a typed effect'
Assert-Equal @($vs.effect.components[1].alternatives).Count 2 'architecture-specific components keep both alternatives'
Assert-Equal @($vs.effect.components[0].alternatives).Count 1 'single components keep the array shape'
$sqlExt = $description.items | Where-Object id -eq 'workloads/sql/vscode-extensions/VSCodeExtensions'
Assert-Equal $sqlExt.effect.extensions[0].alternatives[0].id 'ms-mssql.sql-database-projects-vscode' 'extension lists come from the workload declaration'
$pytorch = $description.workloads | Where-Object id -eq pytorch
Assert-Equal ($pytorch.itemIds -join ',') 'workloads/pytorch/scenario' 'AI scenarios stay one opaque item'
Assert-Equal ($description.items | Where-Object id -eq 'workloads/pytorch/scenario').effect.entryPoint 'src/Workloads/pytorch/install.ps1' 'scenario entry point is described, not executed'
Assert-True (@($pytorch.variants).Count -gt 0) 'scenario variants come from the AI matrix'
Assert-Equal @(($description.workloads | Where-Object id -eq 'local-ai').runtimes).Count 3 'local-ai runtimes are described'
Assert-True (@($description.items | Where-Object { $_.id -like 'workloads/*' -and ($_.reset.status -ne 'unknown' -or $_.implications.restart -ne 'unknown') }).Count -eq 0) 'workload-only items never invent reset or restart facts'

Assert-True (@($description.items | Where-Object { $_.effect.kind -ne 'package.winget' -and (-not $_.description -or $_.title -eq ($_.id -split '/')[-1]) }).Count -eq 0) 'every non-package item has a declared user-facing title, not its identifier'
$packageItems = @($description.items | Where-Object { $_.effect.kind -eq 'package.winget' })
Assert-Equal $packageItems.Count 26 'every preset and workload package is described'
Assert-Equal (@($packageItems | Where-Object { $_.detection.status -eq 'unknown' } | ForEach-Object id) -join ',') 'packages/IntelligentTerminal,packages/SQLServerDeveloper,packages/SSMS' 'packages without verified hints stay unknown'
Assert-True (@($packageItems | Where-Object { $_.detection.status -notin 'hints', 'unknown' }).Count -eq 0) 'package detection is hints or unknown, never authoritative'
$git = $description.items | Where-Object id -eq 'packages/Git'
Assert-Equal $git.effect.alternatives[0].detect.arpDisplayName 'Git' 'exact ARP name comes from the InnoUninstall declaration cleanup uses'
Assert-Equal ($description.items | Where-Object id -eq 'packages/Python').effect.alternatives[0].detect.paths[0] '%LOCALAPPDATA%\Microsoft\WindowsApps\pymanager.exe' 'Python hints follow the pymanager path setup uses'
$vcRedist = ($description.items | Where-Object id -eq 'packages/VCRedist').effect.alternatives
Assert-Equal $vcRedist[0].detect.arpDisplayNamePrefix 'Microsoft Visual C++ v14 Redistributable (x64)' 'architecture-specific hints stay with their package id'
Assert-True (-not $vcRedist[1].Contains('detect')) 'unverified ARM64 hints are omitted, not guessed'
function Get-GitDetect($c) { ($c.items | Where-Object id -eq 'packages/Git').effect.alternatives[0].detect }
$copy = Copy-Description
(Get-GitDetect $copy).commands = @('..\git.exe')
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Invalid command hint*' 'command hints must be bare executable names'
$copy = Copy-Description
(Get-GitDetect $copy).paths = @('%ProgramFiles%\..\x.exe')
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Invalid path hint*' 'path hints cannot traverse out of their root'
$invalidCases = @(
    { param($c) $c.schemaVersion = 3 }
    { param($c) $c.capabilityVersion = 2 }
    { param($c) (Get-GitDetect $c).commands = @('cmd /c calc') }
    { param($c) (Get-GitDetect $c).paths = @('C:\Program Files\Git\cmd\git.exe') }
    { param($c) (Get-GitDetect $c).paths = @('%ProgramFiles%\..\Windows\notepad.exe') }
    { param($c) (Get-GitDetect $c).arpDisplayNamePrefix = 'Git' }
    { param($c) (Get-GitDetect $c).registry = 'HKLM\Software\Git' }
    { param($c) $c.surprise = $true }
    { param($c) $c.source.tree = 'signed' }
    { param($c) $c.execution.supported = $true }
    { param($c) $c.items[0].effect.kind = 'unknown' }
    { param($c) $c.items[0].requiredCapabilities = @('future/1') }
    { param($c) $c.items[0].reset.effect = $c.items[18].effect }
    { param($c) $c.workloads[0].surprise = $true }
    { param($c) $c.workloads[0].kind = 'future' }
)
foreach ($change in $invalidCases) {
    $copy = Copy-Description
    & $change $copy
    Assert-True (-not (Test-PresetSchema $copy)) 'unsupported or dishonest metadata is rejected'
}
$copy = Copy-Description
$copy.presets[0].itemIds += 'registry-system/Unknown'
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Invalid preset item reference*' 'dangling item references fail closed'
$copy = Copy-Description
$copy.items[0].id = $copy.items[1].id
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Duplicate items identity*' 'duplicate identities fail closed'
$copy = Copy-Description
$copy.items[0].handler = 'registry.value/1'
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Inconsistent handler/capability*' 'mismatched handlers fail closed'
$copy = Copy-Description
($copy.workloads | Where-Object id -eq java).itemIds += 'workloads/rust/visual-studio/VisualStudioWorkloads'
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*Invalid workload item reference*' 'workloads cannot reference items outside their phases'
$copy = Copy-Description
($copy.workloads | Where-Object id -eq java).requiredCapabilities = @('package.winget/1')
Assert-ThrowsLike { Assert-DevConfigPresetReferences $copy } '*requiredCapabilities*' 'workload capabilities must match their items'

$scratch = Join-Path ([IO.Path]::GetTempPath()) "source-presets-unit-$PID"
$null = New-Item -ItemType Directory -Path (Join-Path $scratch 'src') -Force
try {
    Copy-Item -LiteralPath (Join-Path $repoRoot 'src\windows-dev-config'), (Join-Path $repoRoot 'src\Workloads') -Destination (Join-Path $scratch 'src') -Recurse
    $fixture = Join-Path $scratch 'src\windows-dev-config\steps\registry-system.ps1'
    $original = [IO.File]::ReadAllText($fixture)
    $changed = $original.Replace("Name        = 'LongPaths'", "Name        = 'LongPathsPrototype'")
    $changed = $changed.Replace("Name -eq 'LongPaths'", "Name -eq 'LongPathsPrototype'")
    $changed = [regex]::Replace($changed, "(Name        = 'LongPathsPrototype'[\s\S]+?Value       = )1", '${1}123')
    Assert-True ($changed.Contains('Value       = 123')) 'fixture changes an actual source declaration'
    [IO.File]::WriteAllText($fixture, $changed)
    $out = Join-Path $scratch 'reference.json'
    & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null
    $updated = [IO.File]::ReadAllText($out) | ConvertFrom-Json -AsHashtable
    $item = $updated.items | Where-Object id -eq 'registry-system/LongPathsPrototype'
    Assert-Equal $item.effect.value 123 'changed declaration changes generated desired value'
    Assert-True ($item.id -in $updated.presets[0].itemIds) 'changed declaration changes Standard identity without a hand-maintained inventory'
    Assert-True ('registry-system/LongPaths' -notin $updated.items.id) 'old identity is not retained as a second inventory'
    $goFile = Join-Path $scratch 'src\windows-dev-config\workloads\go.ps1'
    $goText = [IO.File]::ReadAllText($goFile)
    [IO.File]::WriteAllText($goFile, $goText.Replace("Packages = @('PowerShell', 'Go')", "Packages = @('PowerShell', 'Go', 'Rustup')"))
    & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null
    $goUpdated = [IO.File]::ReadAllText($out) | ConvertFrom-Json -AsHashtable
    Assert-True ('packages/Rustup' -in ($goUpdated.workloads | Where-Object id -eq go).itemIds) 'workload items come from the workload declaration'
    [IO.File]::WriteAllText($goFile, $goText)
    $packagesFile = Join-Path $scratch 'src\windows-dev-config\steps\packages.ps1'
    $packagesText = [IO.File]::ReadAllText($packagesFile)
    $noDetect = [regex]::Replace($packagesText, "\r?\n\s+Detect\s+= @\{ Commands = @\('php\.exe'\) \}", '')
    Assert-True ($noDetect -ne $packagesText) 'fixture removes a package Detect declaration'
    [IO.File]::WriteAllText($packagesFile, $noDetect)
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null } '*Php has no Detect hints*' 'every package must declare its hints or @{}'
    [IO.File]::WriteAllText($packagesFile, $packagesText.Replace("@{ Commands = @('php.exe') }", "@{ Commands = @('php.exe'); Registry = 'HKLM\Software\PHP' }"))
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null } '*Php Detect has unknown keys Registry*' 'unknown hint kinds fail closed'
    [IO.File]::WriteAllText($packagesFile, $packagesText)
    . (Join-Path $repoRoot 'src\windows-dev-config\steps\_registry.ps1')
    . $fixture
    function Get-DevConfigSkipId { param([string] $Name) $Name }
    function New-DevConfigStep {
        param($Name, $Description, [switch] $BestEffort, $Check, $Apply, $ArgumentList, [string[]] $SkipIds)
        @{ Name = $Name; ArgumentList = $ArgumentList }
    }
    function Invoke-DevConfigSteps { param($Steps) $Steps }
    $Script:DevConfigAction = 'Partial'
    $step = @(Invoke-RegistrySystemPhase)[0]
    Assert-Equal $step.Name 'LongPathsPrototype' 'execution uses the same changed declaration identity'
    Assert-Equal $step.ArgumentList[2] $item.effect.value 'execution and generated metadata use the same desired value'

    $filter = "        `$tweaks = @(`$tweaks | Where-Object { `$_.Name -eq 'LongPathsPrototype' })"
    $standardOnly = $changed.Replace($filter, $filter + "`n        `$tweaks += @{ Name = 'FutureSetting'; KeyPath = 'HKCU\Software\Fixture'; ValueName = 'Flag'; Value = 1; Description = 'A new known-shaped item' }")
    [IO.File]::WriteAllText($fixture, $standardOnly)
    & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null
    $added = [IO.File]::ReadAllText($out) | ConvertFrom-Json -AsHashtable
    Assert-True ('registry-system/FutureSetting' -in $added.items.id) 'new known-shaped Standard-only items are not silently dropped'
    Assert-True ('registry-system/FutureSetting' -in $added.presets[0].itemIds) 'new item dynamically joins Standard'
    Assert-True ('registry-system/FutureSetting' -notin $added.presets[1].itemIds) 'new Standard-only item does not leak into Full'
    $divergent = $changed.Replace($filter, $filter + "`n        (`$tweaks | Where-Object { `$_.Name -eq 'LongPathsPrototype' }).Value = 456")
    [IO.File]::WriteAllText($fixture, $divergent)
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null } '*need an explicit per-preset effect contract*' 'divergent preset targets are never silently conflated'
    [IO.File]::WriteAllText($fixture, $changed)
    & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null
    [IO.File]::WriteAllText($out, ([IO.File]::ReadAllText($out).Replace('"value": 123', '"value": 124')))
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out -Check 3>$null 6>$null } '*is out of date*' 'stale source references fail Check'
    [IO.File]::WriteAllText($fixture, $changed.Replace('Value       = 123', 'Value       = (Get-Random)'))
    Remove-Item -LiteralPath $out
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null } '*Catalog generation failed*' 'computed input is rejected without execution'
    Assert-True (-not (Test-Path -LiteralPath $out)) 'failed source generation writes no reference'
    [IO.File]::WriteAllText($fixture, $changed)
    $handler = Join-Path $scratch 'src\windows-dev-config\steps\_registry.ps1'
    [IO.File]::AppendAllText($handler, "`n# different revision`n")
    Assert-ThrowsLike { & $generator -SourcePresets -RepoRoot $scratch -OutFile $out 3>$null 6>$null } '*handler differs*' 'generator never describes a different revision of its shared handler'
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
Write-Host "UNIT_OK: source presets ($script:AssertionCount assertions)"
