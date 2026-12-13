<#
.SYNOPSIS
  Hands Lenovo lighting panels to Windows Dynamic Lighting without Legion Space.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigLenovoLightingNamespace = 'root\WMI'
$Script:DevConfigLenovoLightingClassName = 'LENOVO_GAMEZONE_DATA'
$Script:DevConfigLightingSettingsKey = 'HKCU:\Software\Microsoft\Lighting'

function Test-DevConfigLenovoComputer {
    param([string] $Manufacturer = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Manufacturer)
    return $Manufacturer -match 'LENOVO'
}

function Get-DevConfigLenovoLightingInterface {
    return (Get-CimInstance -Namespace $Script:DevConfigLenovoLightingNamespace -ClassName $Script:DevConfigLenovoLightingClassName -ErrorAction SilentlyContinue |
        Select-Object -First 1)
}

# Lenovo's WMI methods return values through [out] parameters; flatten that into one object.
function Invoke-DevConfigLenovoLightingMethod {
    param(
        [Parameter(Mandatory)] $Interface,
        [Parameter(Mandatory)] [string] $Method,
        [hashtable] $Arguments = @{}
    )
    $result = Invoke-CimMethod -InputObject $Interface -MethodName $Method -Arguments $Arguments -ErrorAction Stop
    $data = if ($result.PSObject.Properties['Data']) { $result.Data } else { $null }
    return [pscustomobject]@{ ReturnValue = [bool]$result.ReturnValue; Data = $data }
}

function Get-DevConfigLenovoLightingPanels {
    return @(Get-CimInstance -Namespace $Script:DevConfigLenovoLightingNamespace -ClassName 'LENOVO_LIGHTING_INFO_LIST' -ErrorAction SilentlyContinue |
        Where-Object { $_.panelid -ne 0 } |
        Sort-Object panelid, zoneid)
}

function Get-DevConfigLightingSettingsKey {
    return $Script:DevConfigLightingSettingsKey
}

function Test-DevConfigLightingSettings {
    param([string] $Key = (Get-DevConfigLightingSettingsKey))
    if (-not (Test-Path -LiteralPath $Key)) {
        return $false
    }
    $values = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
    if (-not $values.PSObject.Properties['AmbientLightingEnabled']) {
        return $false
    }
    return [int]$values.AmbientLightingEnabled -eq 1
}

function Set-DevConfigLightingSettings {
    param([string] $Key = (Get-DevConfigLightingSettingsKey))
    if (-not (Test-Path -LiteralPath $Key)) {
        New-Item -Path $Key -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $Key -Name 'AmbientLightingEnabled' -Value 1 -PropertyType DWord -Force | Out-Null
}

function Invoke-LightingPhase {
    Show-DevConfigPhaseHeader

    if (-not (Test-DevConfigLenovoComputer)) {
        Add-DevConfigNote -Message 'This is not a Lenovo machine, so the Lenovo lighting bridge was skipped.'
        return
    }
    $interface = Get-DevConfigLenovoLightingInterface
    if (-not $interface) {
        Add-DevConfigNote -Message 'The Lenovo gaming WMI interface is missing. Install Lenovo firmware and chipset updates (the drivers workload helps), then run this again.' -Warning
        return
    }

    $dynamicLighting = Invoke-DevConfigLenovoLightingMethod -Interface $interface -Method 'IsSupportDynamicLighting'
    if (-not [int]$dynamicLighting.Data) {
        Add-DevConfigNote -Message 'This Lenovo model does not support Windows Dynamic Lighting, so Legion Space or Vantage is still required for its lights.' -Warning
        return
    }

    $panels = @(Get-DevConfigLenovoLightingPanels)
    Write-Host "  $($panels.Count) Lenovo lighting panel(s) found:"
    foreach ($panel in $panels) {
        Write-Host "    panel $($panel.panelid), zone $($panel.zoneid), RGB support $($panel.IsSupportRGB)" -ForegroundColor DarkGray
    }

    # Both steps only need to run when the state is off; a machine already handed to
    # Windows Dynamic Lighting reports them as already done.
    $steps = @(
        New-DevConfigStep -Name 'LenovoDynamicLighting' -Description 'Hand Lenovo lighting to Windows Dynamic Lighting' -BestEffort `
            -Check {
                $current = Get-DevConfigLenovoLightingInterface
                $supported = Invoke-DevConfigLenovoLightingMethod -Interface $current -Method 'IsSupportDynamicLighting'
                if (-not [int]$supported.Data) { return $true }
                return [int](Invoke-DevConfigLenovoLightingMethod -Interface $current -Method 'GetDynamicLighting').Data -eq 1
            } `
            -Apply {
                $current = Get-DevConfigLenovoLightingInterface
                $null = Invoke-DevConfigLenovoLightingMethod -Interface $current -Method 'SetDynamicLighting' -Arguments @{ Data = [uint32]1 }
            }
        New-DevConfigStep -Name 'WindowsLightingSettings' -Description 'Turn on the Windows Dynamic Lighting setting' -BestEffort `
            -Check { Test-DevConfigLightingSettings } `
            -Apply { Set-DevConfigLightingSettings }
    )
    Invoke-DevConfigSteps -Steps $steps

    Add-DevConfigNote -Message 'Windows controls the Lenovo lights now: use Settings > Personalization > Dynamic Lighting. Legion Space is not needed.'
}
