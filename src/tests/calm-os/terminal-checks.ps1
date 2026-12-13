$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$stepsDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
foreach ($helper in '_console.ps1', '_step-runner.ps1', '_elevation.ps1', '_reboot-resume.ps1', '_registry.ps1', '_environment.ps1', '_retry.ps1', '_terminal.ps1', '_winget.ps1', '_pwsh-bootstrap.ps1', '_workload.ps1') {
    . (Join-Path $stepsDir $helper)
}

$workloadDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\workloads'
$full = Get-DevConfigWorkload -Directory $workloadDir -Workload 'terminal' -Action 'Full'
$partial = Get-DevConfigWorkload -Directory $workloadDir -Workload 'terminal' -Action 'Partial'
$uninstall = Get-DevConfigWorkload -Directory $workloadDir -Workload 'terminal' -Action 'Uninstall'

Assert-Equal $full.Name 'TERMINAL' 'The profile should be named TERMINAL'
Assert-Equal @($full.Phases)[0].File 'prerequisites.ps1' 'TERMINAL should start with the shared prerequisites'
Assert-Equal @($full.Phases)[-1].File 'wsl.ps1' 'TERMINAL must end with WSL so its restart comes last'

# Command-line only: GUI apps and their phases are dropped in every action.
$guiPackages = @('VSCode', 'PowerToys')
$guiPhases = @('vscode-extensions.ps1', 'powershell-analyzer.ps1', 'edge.ps1')
foreach ($definition in @($full, $partial, $uninstall)) {
    foreach ($phase in @($definition.Phases)) {
        Assert-True ($phase.File -notin $guiPhases) "TERMINAL should not run $($phase.File)"
        if ($phase.ContainsKey('Parameters') -and $phase.Parameters.ContainsKey('Packages')) {
            foreach ($guiPackage in $guiPackages) {
                Assert-True ($guiPackage -notin $phase.Parameters.Packages) "TERMINAL should not install $guiPackage"
            }
        }
    }
}

# Toolchains and agent tooling stay, and OpenCode gets providers as well as MCP servers.
$fullPackages = @($full.Phases | Where-Object { $_.ContainsKey('Parameters') -and $_.Parameters.ContainsKey('Packages') } | ForEach-Object { $_.Parameters.Packages })
foreach ($toolchain in 'PowerShell', 'DotnetSdk', 'Python', 'UV', 'NodeJS', 'Go', 'Java', 'Rustup', 'Php', 'Sqlcmd', 'OpenCode', 'OhMyPi', 'Starship') {
    Assert-True ($toolchain -in $fullPackages) "TERMINAL should keep $toolchain"
}
$opencodePhase = @($full.Phases | Where-Object { $_.File -eq 'opencode.ps1' })
Assert-Equal $opencodePhase.Count 1 'TERMINAL should configure OpenCode once'
Assert-True ([bool]$opencodePhase[0].Parameters['IncludeProviders']) 'TERMINAL should configure model providers'

# Every composed phase must resolve through the engine's own validation.
$index = 0
foreach ($phase in @($full.Phases)) {
    $index++
    . (Join-Path $stepsDir $phase.File)
    $Script:DevConfigPhaseIndex = $index
    $Script:DevConfigPhaseTotal = @($full.Phases).Count
    $Script:DevConfigPhaseTitle = $phase.Title
    $Script:DevConfigPhaseHeaderShown = $false
    $null = Resolve-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath (Join-Path $PSScriptRoot '..\..\windows-dev-config\dev-config.ps1')
}

$setupScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\terminal\setup.ps1') -Raw
Assert-True ($setupScript -match '-Workload terminal') 'TERMINAL setup should route through its workload'

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\manifest.yml') -Raw
Assert-True ($manifest -match '(?m)^\s*- id: terminal\s*$') 'Manifest should list the TERMINAL flow'
Assert-True ($manifest -match 'Workloads/terminal/setup\.ps1') 'Manifest should point at the TERMINAL setup'

$probe = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\terminal\probe.ps1') -Raw
$expected = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\terminal\expected.txt') -Raw).Trim()
Assert-Equal $expected 'TERMINAL ready' 'Probe expected output should be stable'
Assert-True ($probe -match [regex]::Escape("'$expected'")) 'Probe should print the expected line'

Write-Output "UNIT_OK: terminal-profile ($($script:AssertionCount) assertions)"
