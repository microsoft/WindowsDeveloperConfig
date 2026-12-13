$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$stepsDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
foreach ($helper in '_console.ps1', '_step-runner.ps1', '_elevation.ps1', '_reboot-resume.ps1', '_registry.ps1', '_environment.ps1', '_retry.ps1', '_terminal.ps1', '_winget.ps1', '_pwsh-bootstrap.ps1', '_workload.ps1') {
    . (Join-Path $stepsDir $helper)
}

$workloadDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\workloads'
$full = Get-DevConfigWorkload -Directory $workloadDir -Workload 'mago' -Action 'Full'
$partial = Get-DevConfigWorkload -Directory $workloadDir -Workload 'mago' -Action 'Partial'
$uninstall = Get-DevConfigWorkload -Directory $workloadDir -Workload 'mago' -Action 'Uninstall'

Assert-Equal $full.Name 'MAGO' 'The profile should be named MAGO'
Assert-Equal @($full.Phases)[0].File 'prerequisites.ps1' 'MAGO should start with the shared prerequisites'
Assert-Equal @($full.Phases)[-1].File 'wsl.ps1' 'MAGO must end with WSL so its restart comes last'
foreach ($phaseFile in 'drivers.ps1', 'lighting.ps1') {
    Assert-True (@($full.Phases | Where-Object { $_.File -eq $phaseFile }).Count -gt 0) "MAGO should include $phaseFile"
}
Assert-True (@($partial.Phases | Where-Object { $_.File -in @('drivers.ps1', 'lighting.ps1') }).Count -eq 0) 'The partial action should not install drivers or lighting'
Assert-True (@($uninstall.Phases | Where-Object { $_.File -in @('drivers.ps1', 'lighting.ps1') }).Count -eq 0) 'Uninstall should not run driver or lighting phases'

# Terminal-first: IDE-only pieces are dropped from every action.
$ideOnlyPackages = @('VisualStudioCommunity', 'SQLServerDeveloper', 'SSMS')
foreach ($definition in @($full, $partial, $uninstall)) {
    foreach ($phase in @($definition.Phases)) {
        if ($phase.ContainsKey('Parameters') -and $phase.Parameters.ContainsKey('Packages')) {
            foreach ($idePackage in $ideOnlyPackages) {
                Assert-True ($idePackage -notin $phase.Parameters.Packages) "MAGO should not install $idePackage"
            }
        }
    }
}
$fullPackages = @($full.Phases | Where-Object { $_.ContainsKey('Parameters') -and $_.Parameters.ContainsKey('Packages') } | ForEach-Object { $_.Parameters.Packages })
Assert-True ('Sqlcmd' -in $fullPackages) 'MAGO should keep the SQL command-line tools'
Assert-True (@($full.Phases | Where-Object { $_.File -eq 'visual-studio.ps1' }).Count -eq 0) 'MAGO should not run the Visual Studio workload phase'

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

$setupScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\mago\setup.ps1') -Raw
Assert-True ($setupScript -match '-Workload mago') 'MAGO setup should route through its workload'

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\manifest.yml') -Raw
Assert-True ($manifest -match '(?m)^\s*- id: mago\s*$') 'Manifest should list the MAGO flow'
Assert-True ($manifest -match 'Workloads/mago/setup\.ps1') 'Manifest should point at the MAGO setup'
Assert-True ($manifest -notmatch '(?m)^\s*- id: mage\s*$') 'Manifest should no longer list MAGE'

$probe = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\mago\probe.ps1') -Raw
$expected = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\mago\expected.txt') -Raw).Trim()
Assert-Equal $expected 'MAGO ready' 'Probe expected output should be stable'
Assert-True ($probe -match [regex]::Escape("'$expected'")) 'Probe should print the expected line'

Write-Output "UNIT_OK: mago-profile ($($script:AssertionCount) assertions)"
