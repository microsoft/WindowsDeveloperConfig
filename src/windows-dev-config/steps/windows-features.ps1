<#
.SYNOPSIS
  Turns on the Windows features the developer environment and sandbox testing rely on.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Windows Sandbox ships with Windows Pro and later; Home reports the feature as unavailable.
function Get-DevConfigWindowsEditionId {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $edition = (Get-ItemProperty -LiteralPath $key -Name EditionID -ErrorAction SilentlyContinue).EditionID
    if ($edition) {
        return $edition
    }
    return (Get-CimInstance Win32_OperatingSystem).Caption
}

function Test-DevConfigWindowsSandboxSupported {
    param([string] $Edition = (Get-DevConfigWindowsEditionId))
    # Home editions install as Core, CoreSingleLanguage, or CoreCountrySpecific.
    return $Edition -notmatch '^Core'
}

function Test-DevConfigWindowsSandboxEnabled {
    $query = "(Get-WindowsOptionalFeature -Online -FeatureName 'Containers-DisposableClientVM').State"
    $state = if ($PSVersionTable.PSEdition -eq 'Desktop') {
        (Get-WindowsOptionalFeature -Online -FeatureName 'Containers-DisposableClientVM' -ErrorAction Stop).State
    } else {
        # The Dism cmdlets fail to load in PowerShell 7 on some machines ("Class not registered"),
        # so ask Windows PowerShell, whose output is the locale-independent State name.
        $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $result = Invoke-DevConfigNativeCommand -FilePath $shell -Arguments @('-NoProfile', '-NonInteractive', '-Command', $query) -TimeoutSeconds 300
        if ($result.ExitCode -ne 0) {
            throw "Could not query the Windows Sandbox feature state (exit code $($result.ExitCode)): $(([string]$result.Output).Trim())"
        }
        $result.Output
    }
    return ([string]$state).Trim() -eq 'Enabled'
}

function Enable-DevConfigWindowsSandbox {
    $exitCode = Invoke-DevConfigProcess -FilePath 'dism.exe' -NoNewWindow -TimeoutSeconds 1200 -Arguments @(
        '/online', '/enable-feature', '/featurename:Containers-DisposableClientVM', '/all', '/norestart', '/quiet'
    )
    # 3010 is "enabled, restart required"; the WSL phase later in the run restarts when needed.
    if ($exitCode -eq 3010) {
        Add-DevConfigNote -Message 'Windows Sandbox was turned on and needs a restart before it can run.' -Warning
        return
    }
    if ($exitCode -ne 0) {
        throw "Could not turn on the Windows Sandbox feature (dism exit code $exitCode)."
    }
}

function Invoke-WindowsFeaturesPhase {
    Show-DevConfigPhaseHeader
    if (-not (Test-DevConfigWindowsSandboxSupported)) {
        Add-DevConfigNote -Message "Windows Sandbox needs Windows Pro, and this edition is $(Get-DevConfigWindowsEditionId). Upgrade in Settings > System > Activation, then run setup again to turn it on."
        return
    }
    $steps = @(
        New-DevConfigStep -Name 'WindowsSandbox' -Description 'Turn on the Windows Sandbox feature.' -BestEffort `
            -Check { Test-DevConfigWindowsSandboxEnabled } `
            -Apply { Enable-DevConfigWindowsSandbox }
    )
    Invoke-DevConfigSteps -Steps $steps
}
