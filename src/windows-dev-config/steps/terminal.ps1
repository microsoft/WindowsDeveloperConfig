<#
.SYNOPSIS
  Dark theme and Windows Terminal profile defaults.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The theme values DarkTheme sets (and Uninstall resets) are in definitions.json.
$Script:DevConfigThemeSettings = @(Get-DevConfigStepSettings -Phase 'terminal' -Step 'DarkTheme')

function Test-DevConfigDarkThemeSet {
    param(
        [object[]] $Settings = $Script:DevConfigThemeSettings
    )
    foreach ($setting in $Settings) {
        if (-not (Test-DevConfigRegistryValue -KeyPath $setting.KeyPath -ValueName $setting.ValueName -Value $setting.Value)) {
            return $false
        }
    }
    return $true
}

function Set-DevConfigDarkTheme {
    param(
        [object[]] $Settings = $Script:DevConfigThemeSettings
    )
    foreach ($setting in $Settings) {
        Set-DevConfigRegistryValue -KeyPath $setting.KeyPath -ValueName $setting.ValueName -Value $setting.Value
    }
}

function Test-DevConfigPs7DefaultProfile {
    $path = Get-DevConfigTerminalSettingsPath
    if (-not $path) {
        # Missing settings still need configuration when Terminal is installed but has not launched.
        return (-not (Get-DevConfigTerminalSettingsTarget))
    }

    $settings = Read-DevConfigTerminalSettings -Path $path
    $current  = Get-DevConfigJsonValue -Object $settings -Path 'defaultProfile'
    if (-not $current) {
        return $false
    }
    if ($current -eq $Script:DevConfigPs7ProfileName) {
        return $true
    }

    $ps7 = Find-DevConfigPs7Profile -Settings $settings
    return [bool]($ps7 -and $current -eq (Get-DevConfigJsonValue -Object $ps7 -Path 'guid'))
}

function Set-DevConfigPs7DefaultProfile {
    $path = Get-DevConfigTerminalSettingsTarget
    if (-not $path) {
        throw 'Windows Terminal is not installed, so its default profile cannot be set.'
    }

    $settings = Read-DevConfigTerminalSettings -Path $path
    $ps7      = Find-DevConfigPs7Profile -Settings $settings

    # The documented profile name works before Terminal has listed the PowerShell 7 profile.
    $profileRef = if ($ps7) {
        Get-DevConfigJsonValue -Object $ps7 -Path 'guid'
    } else {
        $Script:DevConfigPs7ProfileName
    }

    Set-DevConfigJsonProperty -Object $settings -Name 'defaultProfile' -Value $profileRef
    Save-DevConfigTerminalSettings -Path $path -Settings $settings
    Write-Host "Set the Windows Terminal default profile to '$profileRef'."
}

function Invoke-TerminalPhase {
    # DarkTheme leaves a skipped theme setting as it is; with both skipped it has nothing to set, so it is skipped too.
    # Uninstall resets its settings from definitions.json.
    $themeIds = @($Script:DevConfigThemeSettings | ForEach-Object { Get-DevConfigSkipId -Name $_.Name })
    $themeSettings = @($Script:DevConfigThemeSettings | Where-Object { -not (Test-DevConfigSkipped -Id (Get-DevConfigSkipId -Name $_.Name)) })
    $darkThemeSkipIds = if ($themeSettings.Count -gt 0) {
        @(Get-DevConfigSkipId -Name 'DarkTheme')
    } else {
        @(Get-DevConfigSkipId -Name 'DarkTheme') + $themeIds
    }

    Invoke-DevConfigSteps -Steps @(
        New-DevConfigOperation -Name 'DarkTheme' `
            -Install (New-DevConfigStep -Name 'DarkTheme' -SkipIds $darkThemeSkipIds -SettingIds $themeIds `
                -Check { param($Settings) Test-DevConfigDarkThemeSet -Settings $Settings } `
                -Apply { param($Settings) Set-DevConfigDarkTheme -Settings $Settings } `
                -ArgumentList @(, $themeSettings))
        New-DevConfigOperation -Name 'Ps7DefaultProfile' `
            -Install (New-DevConfigStep -Name 'Ps7DefaultProfile' `
                -Check { Test-DevConfigPs7DefaultProfile } `
                -Apply { Set-DevConfigPs7DefaultProfile }) `
            -Uninstall (New-DevConfigStep -Name 'Ps7DefaultProfile' `
                -Check { param($DistributionName) Reset-DevConfigTerminal -DistributionName $DistributionName -CheckOnly } `
                -Apply { param($DistributionName) Reset-DevConfigTerminal -DistributionName $DistributionName } `
                -ArgumentList @($Script:DevConfigWslDistributionName))
    )
}
