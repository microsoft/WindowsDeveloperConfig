$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$stepsDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
foreach ($helper in '_console.ps1', '_step-runner.ps1', '_elevation.ps1', '_reboot-resume.ps1', '_registry.ps1', '_environment.ps1', '_retry.ps1', '_terminal.ps1', '_winget.ps1', '_pwsh-bootstrap.ps1', '_workload.ps1') {
    . (Join-Path $stepsDir $helper)
}
. (Join-Path $stepsDir 'drivers.ps1')

# --- class priority -------------------------------------------------------------
Assert-Equal (Get-DevConfigDriverClassPriority -Class 'Firmware') 0 'Firmware should run first'
Assert-Equal (Get-DevConfigDriverClassPriority -Class 'Display') 5 'Display should follow chipset'
Assert-Equal (Get-DevConfigDriverClassPriority -Class 'display') 5 'Classes should match case-insensitively'
Assert-Equal (Get-DevConfigDriverClassPriority -Class 'Net') 7 'Networking should follow graphics'
Assert-Equal (Get-DevConfigDriverClassPriority -Class 'NotAClass') 50 'Unknown classes should sort last'
Assert-Equal (Get-DevConfigDriverClassPriority -Class '') 50 'A missing class should sort last'

# --- defensive COM property reads ----------------------------------------------
$fake = [pscustomobject]@{ Title = 'Example'; DriverClass = 'Display' }
Assert-Equal (Get-DevConfigDriverUpdateProperty -Update $fake -Name 'Title') 'Example' 'Existing properties should be read'
Assert-Equal (Get-DevConfigDriverUpdateProperty -Update $fake -Name 'DriverClass') 'Display' 'Driver class should be read'
Assert-Equal (Get-DevConfigDriverUpdateProperty -Update $fake -Name 'DriverVerString') '' 'Missing properties should be empty, not an error'
$nullValue = [pscustomobject]@{ DriverClass = $null }
Assert-Equal (Get-DevConfigDriverUpdateProperty -Update $nullValue -Name 'DriverClass') '' 'Null properties should be empty'

# --- ordering -------------------------------------------------------------------
$updates = @(
    [pscustomobject]@{ DriverClass = 'Net'; Title = 'Network driver' }
    [pscustomobject]@{ DriverClass = 'Display'; Title = 'Display driver' }
    [pscustomobject]@{ DriverClass = 'Firmware'; Title = 'Firmware update' }
    [pscustomobject]@{ Title = 'Unknown class' }
)
$sorted = @(Get-DevConfigSortedDriverUpdates -Updates $updates)
Assert-Equal (($sorted | ForEach-Object { Get-DevConfigDriverUpdateProperty -Update $_ -Name 'Title' }) -join ',') 'Firmware update,Display driver,Network driver,Unknown class' 'Updates should install firmware, graphics, network, then unknown classes'
Assert-Equal @(Get-DevConfigSortedDriverUpdates -Updates @()).Count 0 'An empty offer should stay empty'

# --- workload composition --------------------------------------------------------
$workloadDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\workloads'
$definition = Get-DevConfigWorkload -Directory $workloadDir -Workload 'drivers' -Action 'Full'
Assert-Equal @($definition['Phases']).Count 3 'Drivers should run inventory, updates, and verification'
Assert-Equal (@($definition['Phases'] | ForEach-Object { $_.Function }) -join ',') 'Invoke-DriverInventoryPhase,Invoke-DriverUpdatePhase,Invoke-DriverVerifyPhase' 'Driver phases should be ordered'

$index = 0
foreach ($phase in @($definition['Phases'])) {
    $index++
    . (Join-Path $stepsDir $phase.File)
    $Script:DevConfigPhaseIndex = $index
    $Script:DevConfigPhaseTotal = @($definition['Phases']).Count
    $Script:DevConfigPhaseTitle = $phase.Title
    $Script:DevConfigPhaseHeaderShown = $false
    $null = Resolve-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath (Join-Path $PSScriptRoot '..\..\windows-dev-config\dev-config.ps1')
}

# --- entry point and manifest ------------------------------------------------------
$setupScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\drivers\setup.ps1') -Raw
Assert-True ($setupScript -match '-Workload drivers') 'Drivers setup should route through its workload'

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\manifest.yml') -Raw
Assert-True ($manifest -match '(?m)^\s*- id: drivers\s*$') 'Manifest should list the drivers flow'
Assert-True ($manifest -match 'Workloads/drivers/setup\.ps1') 'Manifest should point at the drivers setup'

$probe = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\drivers\probe.ps1') -Raw
$expected = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\drivers\expected.txt') -Raw).Trim()
Assert-Equal $expected 'Drivers ready' 'Probe expected output should be stable'
Assert-True ($probe -match [regex]::Escape("'$expected'")) 'Probe should print the expected line'

Write-Output "UNIT_OK: drivers-phase ($($script:AssertionCount) assertions)"
