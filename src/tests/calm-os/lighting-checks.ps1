$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$stepsDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
foreach ($helper in '_console.ps1', '_step-runner.ps1', '_elevation.ps1', '_reboot-resume.ps1', '_registry.ps1', '_environment.ps1', '_retry.ps1', '_terminal.ps1', '_winget.ps1', '_pwsh-bootstrap.ps1', '_workload.ps1') {
    . (Join-Path $stepsDir $helper)
}
. (Join-Path $stepsDir 'lighting.ps1')

# --- vendor detection -----------------------------------------------------------
Assert-True (Test-DevConfigLenovoComputer -Manufacturer 'LENOVO') 'Lenovo should be recognized'
Assert-True (Test-DevConfigLenovoComputer -Manufacturer 'Lenovo') 'Vendor matching should be case-insensitive'
Assert-True (-not (Test-DevConfigLenovoComputer -Manufacturer 'Dell Inc.')) 'Other vendors should not match'
Assert-True (-not (Test-DevConfigLenovoComputer -Manufacturer '')) 'An empty manufacturer should not match'

# --- Windows Lighting setting ---------------------------------------------------
if ($env:OS -eq 'Windows_NT') {
    $testKey = "HKCU:\Software\WindowsDevConfig-Test-$([guid]::NewGuid().ToString('N'))"
    try {
        Assert-True (-not (Test-DevConfigLightingSettings -Key $testKey)) 'A missing key should not count as configured'
        Set-DevConfigLightingSettings -Key $testKey
        Assert-True (Test-DevConfigLightingSettings -Key $testKey) 'Setting the value should configure it'
        Set-DevConfigLightingSettings -Key $testKey
        Assert-True (Test-DevConfigLightingSettings -Key $testKey) 'Setting it twice should stay configured'
        Set-ItemProperty -LiteralPath $testKey -Name 'AmbientLightingEnabled' -Value 0
        Assert-True (-not (Test-DevConfigLightingSettings -Key $testKey)) 'A disabled value should not count as configured'
    } finally {
        Remove-Item -LiteralPath $testKey -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- workload composition --------------------------------------------------------
$workloadDir = Join-Path $PSScriptRoot '..\..\windows-dev-config\workloads'
$definition = Get-DevConfigWorkload -Directory $workloadDir -Workload 'lighting' -Action 'Full'
Assert-Equal @($definition['Phases']).Count 1 'Lighting should run one phase'
Assert-Equal @($definition['Phases'])[0].Function 'Invoke-LightingPhase' 'Lighting phase should be the bridge'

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
$setupScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\lighting\setup.ps1') -Raw
Assert-True ($setupScript -match '-Workload lighting') 'Lighting setup should route through its workload'

$installScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\windows-dev-config\steps\lighting.ps1') -Raw
Assert-True ($installScript -match 'SetDynamicLighting') 'The bridge should use Lenovo''s Dynamic Lighting method'
Assert-True ($installScript -match 'IsSupportDynamicLighting') 'The bridge should check model support first'
Assert-True ($installScript -notmatch 'Legion Space.*winget|winget.*Legion') 'The workload must never install Legion Space'

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\manifest.yml') -Raw
Assert-True ($manifest -match '(?m)^\s*- id: lighting\s*$') 'Manifest should list the lighting flow'
Assert-True ($manifest -match 'Workloads/lighting/setup\.ps1') 'Manifest should point at the lighting setup'

$probe = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lighting\probe.ps1') -Raw
$expected = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lighting\expected.txt') -Raw).Trim()
Assert-Equal $expected 'Lighting ready' 'Probe expected output should be stable'
Assert-True ($probe -match [regex]::Escape("'$expected'")) 'Probe should print the expected line'

Write-Output "UNIT_OK: lighting-phase ($($script:AssertionCount) assertions)"
