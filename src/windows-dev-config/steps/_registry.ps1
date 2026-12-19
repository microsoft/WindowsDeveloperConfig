<#
.SYNOPSIS
  Shared registry read/write helpers used by every registry-based phase.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Convert-DevConfigRegistryPath {
    param(
        [Parameter(Mandatory)] [string] $KeyPath
    )
    # Source data omits the drive colon required by the registry PowerShell provider.
    return $KeyPath -replace '^(HKCU|HKLM|HKCR|HKU|HKCC)\\', '$1:\'
}

function Test-DevConfigRegistryValue {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [Parameter(Mandatory)] $Value
    )
    $psPath  = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    $current = Get-ItemProperty -Path $psPath -Name $ValueName -ErrorAction SilentlyContinue
    if (-not $current) {
        return $false
    }
    $prop = $current.PSObject.Properties[$ValueName]
    if ($Value -is [byte[]]) {
        return ($prop) -and ($prop.Value -is [byte[]]) -and
            ([BitConverter]::ToString($prop.Value) -eq [BitConverter]::ToString($Value))
    }
    return ($prop) -and ($prop.Value -eq $Value)
}

function Set-DevConfigRegistryValue {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [Parameter(Mandatory)] $Value,
        [string] $Type = 'DWord'
    )
    $psPath = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    try {
        if (-not (Test-Path -LiteralPath $psPath)) {
            New-Item -Path $psPath -Force | Out-Null
        }
        New-ItemProperty -Path $psPath -Name $ValueName -Value $Value -PropertyType $Type -Force | Out-Null
    } catch [System.UnauthorizedAccessException] {
        throw [System.UnauthorizedAccessException]::new(
            "Windows blocked changing $psPath\$ValueName. Administrator access or Windows policy may restrict this setting.",
            $_.Exception)
    }
}

function Test-DevConfigRegistryValueAbsent {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName
    )
    $path = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    if (-not (Test-Path -LiteralPath $path)) {
        return $true
    }
    return (Get-Item -LiteralPath $path).GetValueNames() -notcontains $ValueName
}

function Get-DevConfigRegistryOperation {
    param(
        [Parameter(Mandatory)] [hashtable] $Setting,
        [switch] $Reset
    )
    foreach ($key in @('Name', 'KeyPath', 'ValueName')) {
        if (-not $Setting.ContainsKey($key) -or -not $Setting[$key]) {
            throw 'A registry declaration requires Name, KeyPath, and ValueName.'
        }
    }
    $remove = $Reset -and -not $Setting.ContainsKey('ResetValue')
    $value = $Setting['Value']
    if ($Reset) { $value = $Setting['ResetValue'] }
    if ($remove) { $value = $null }
    return [ordered]@{
        kind      = if ($remove) { 'registry.remove' } else { 'registry.set' }
        keyPath   = $Setting.KeyPath
        valueName = $Setting.ValueName
        type      = if ($remove) { $null } elseif ($Setting.ContainsKey('Type')) { $Setting.Type } else { 'DWord' }
        value     = $value
    }
}

function New-DevConfigRegistryStep {
    param(
        [Parameter(Mandatory)] [hashtable] $Setting,
        [switch] $Reset,
        # -Skip ids that leave the setting alone; the default is <phase>/<setting Name>, for applying and resetting alike.
        [string[]] $SkipIds
    )
    if (-not $SkipIds) {
        $SkipIds = @(Get-DevConfigSkipId -Name $Setting.Name)
    }
    $operation = Get-DevConfigRegistryOperation -Setting $Setting -Reset:$Reset
    if ($operation.kind -eq 'registry.remove') {
        return New-DevConfigStep -Name "$($Setting.Name)Reset" -Description "Reset $($Setting.ValueName)" -BestEffort -SkipIds $SkipIds `
            -Check {
                param($KeyPath, $ValueName)
                Test-DevConfigRegistryValueAbsent -KeyPath $KeyPath -ValueName $ValueName
            } `
            -Apply {
                param($KeyPath, $ValueName)
                $path = Convert-DevConfigRegistryPath -KeyPath $KeyPath
                Remove-ItemProperty -LiteralPath $path -Name $ValueName -ErrorAction Stop
            } `
            -ArgumentList @($operation.keyPath, $operation.valueName)
    }

    if ($Reset) {
        $Setting = $Setting.Clone()
        $Setting.Name = "$($Setting.Name)Reset"
        $Setting.Description = "Reset $($Setting.ValueName)"
        $Setting.BestEffort = $true
    }

    New-DevConfigStep -Name $Setting.Name -Description $Setting.Description -SkipIds $SkipIds `
        -BestEffort:([bool]$Setting['BestEffort']) `
        -Check {
            param($KeyPath, $ValueName, $Value)
            Test-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value
        } `
        -Apply {
            param($KeyPath, $ValueName, $Value, $Type)
            Set-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value -Type $Type
        } `
        -ArgumentList @($operation.keyPath, $operation.valueName, $operation.value, $operation.type)
}
