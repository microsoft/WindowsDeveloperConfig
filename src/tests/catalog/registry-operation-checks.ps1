$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')
. (Join-Path $PSScriptRoot '..\..\windows-dev-config\steps\_registry.ps1')

# Capture the real handler's closures without touching the machine.
function Get-DevConfigSkipId { param([string] $Name) $Name }
function New-DevConfigStep {
    param($Name, $Description, [switch] $BestEffort, $Check, $Apply, $ArgumentList, [string[]] $SkipIds)
    @{ Name = $Name; Description = $Description; BestEffort = [bool]$BestEffort; Check = $Check; Apply = $Apply; ArgumentList = $ArgumentList }
}
function Test-DevConfigRegistryValue {
    param($KeyPath, $ValueName, $Value)
    if ($Value -is [byte[]]) {
        return $null -ne $script:stored -and
            [BitConverter]::ToString($script:stored) -eq [BitConverter]::ToString($Value)
    }
    return $null -ne $script:stored -and $script:stored -eq $Value
}
function Set-DevConfigRegistryValue {
    param($KeyPath, $ValueName, $Value, $Type)
    $script:stored = $Value
    $script:lastType = $Type
}
function Test-DevConfigRegistryValueAbsent {
    param($KeyPath, $ValueName)
    return $null -eq $script:stored
}
function Remove-ItemProperty {
    param($LiteralPath, $Name, $ErrorAction)
    $script:removedPath = $LiteralPath
    $script:stored = $null
}

$cases = @(
    @{ Name = 'Zero'; KeyPath = 'HKCU\Software\Fixture'; ValueName = 'Flag'; Value = 0; Description = 'Set zero' }
    @{ Name = 'Binary'; KeyPath = 'HKCU\Software\Fixture'; ValueName = 'Bytes'; Type = 'Binary'; Value = [byte[]](1, 0, 255); Description = 'Set bytes' }
    @{ Name = 'ResetZero'; KeyPath = 'HKLM\Software\Fixture'; ValueName = 'Flag'; Value = 3; ResetValue = 0; Description = 'Set flag' }
)
foreach ($setting in $cases) {
    foreach ($reset in @($false, $true)) {
        $script:stored = if ($reset) { $setting.Value } else { $null }
        $operation = Get-DevConfigRegistryOperation -Setting $setting -Reset:$reset
        $step = New-DevConfigRegistryStep -Setting $setting -Reset:$reset
        $arguments = $step.ArgumentList
        Assert-True (-not (& $step.Check @arguments)) "$($setting.Name) starts unchecked (reset=$reset)"
        & $step.Apply @arguments
        Assert-True ([bool](& $step.Check @arguments)) "$($setting.Name) checks after apply (reset=$reset)"
        Assert-Equal $step.Name $(if ($reset) { "$($setting.Name)Reset" } else { $setting.Name }) 'step naming is preserved'
        Assert-Equal $step.BestEffort $reset 'resets remain best effort'
        if ($operation.kind -eq 'registry.remove') {
            Assert-Equal $script:removedPath 'HKCU:\Software\Fixture' 'reset removes the declared value using provider path'
        } else {
            Assert-Equal $script:lastType $operation.type 'apply uses the described registry type'
            Assert-Equal $step.ArgumentList[0] $operation.keyPath 'apply uses the described key'
            if ($setting.Value -is [byte[]] -and -not $reset) {
                Assert-True ($step.ArgumentList[2] -is [byte[]]) 'binary payload retains its byte-array type through normalization'
            }
        }
    }
}
Assert-Equal $cases[2].Value 3 'reset never mutates the original desired value'
$resetOnly = @{
    Name = 'ResetOnly'; KeyPath = 'HKLM\Software\Fixture'; ValueName = 'Profile'
    Type = 'String'; ResetValue = 'default'
}
$step = New-DevConfigRegistryStep -Setting $resetOnly -Reset
$arguments = $step.ArgumentList
& $step.Apply @arguments
Assert-True ([bool](& $step.Check @arguments)) 'uninstall-only declarations do not require a setup Value'
Assert-Equal $script:stored 'default' 'uninstall-only explicit target is preserved'
$resetOnly.Remove('ResetValue')
$step = New-DevConfigRegistryStep -Setting $resetOnly -Reset
$arguments = $step.ArgumentList
& $step.Apply @arguments
Assert-True ([bool](& $step.Check @arguments)) 'uninstall-only removal does not require a setup Value'
Assert-ThrowsLike { Get-DevConfigRegistryOperation -Setting @{ Name = 'Invalid' } } '*requires Name, KeyPath, and ValueName*' 'missing declaration fields fail closed'
Write-Host "UNIT_OK: registry operations ($script:AssertionCount assertions)"
