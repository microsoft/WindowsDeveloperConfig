<#
.SYNOPSIS
  Turns on the Windows features the developer environment and sandbox testing rely on.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Windows Sandbox and Hyper-V ship with Windows Pro and later; Home reports them as unavailable.
function Get-DevConfigWindowsEditionId {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $edition = (Get-ItemProperty -LiteralPath $key -Name EditionID -ErrorAction SilentlyContinue).EditionID
    if ($edition) {
        return $edition
    }
    return (Get-CimInstance Win32_OperatingSystem).Caption
}

function Test-DevConfigWindowsProEdition {
    param([string] $Edition = (Get-DevConfigWindowsEditionId))
    # Home editions install as Core, CoreSingleLanguage, or CoreCountrySpecific.
    return $Edition -notmatch '^Core'
}

# Returns Enabled, Disabled, or Absent, using the State name so the result is locale-independent.
function Get-DevConfigOptionalFeatureState {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    $query = "try { (Get-WindowsOptionalFeature -Online -FeatureName '$Name' -ErrorAction Stop).State } catch { 'Absent' }"
    $state = if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Invoke-Expression $query
    } else {
        # The Dism cmdlets fail to load in PowerShell 7 on some machines ("Class not registered"),
        # so ask Windows PowerShell, which always has them.
        $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $result = Invoke-DevConfigNativeCommand -FilePath $shell -Arguments @('-NoProfile', '-NonInteractive', '-Command', $query) -TimeoutSeconds 300
        if ($result.ExitCode -ne 0) {
            throw "Could not query the '$Name' Windows feature state (exit code $($result.ExitCode)): $(([string]$result.Output).Trim())"
        }
        $result.Output
    }
    return ([string]$state).Trim()
}

function Enable-DevConfigOptionalFeature {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Label
    )
    $exitCode = Invoke-DevConfigProcess -FilePath 'dism.exe' -NoNewWindow -TimeoutSeconds 1800 -Arguments @(
        '/online', '/enable-feature', "/featurename:$Name", '/all', '/norestart', '/quiet'
    )
    # 3010 is "enabled, restart required"; the WSL phase later in the run restarts when needed.
    if ($exitCode -eq 3010) {
        Add-DevConfigNote -Message "$Label was turned on and needs a restart before it can run." -Warning
        return
    }
    if ($exitCode -ne 0) {
        throw "Could not turn on the $Label Windows feature (dism exit code $exitCode)."
    }
}

function Invoke-WindowsFeaturesPhase {
    Show-DevConfigPhaseHeader

    $pro = Test-DevConfigWindowsProEdition
    $features = @(
        @{ Name = 'Containers-DisposableClientVM'; Label = 'Windows Sandbox'; ProOnly = $true }
        @{ Name = 'HypervisorPlatform'; Label = 'Windows Hypervisor Platform'; ProOnly = $false }
    )
    # The full experience also sets up Hyper-V for VMs and the sandbox's virtualization.
    if ($Script:DevConfigAction -eq 'Full') {
        $features += @{ Name = 'Microsoft-Hyper-V-All'; Label = 'Hyper-V'; ProOnly = $true }
    }

    $available = @($features | Where-Object { $pro -or -not $_.ProOnly })
    if (-not $pro) {
        $edition = Get-DevConfigWindowsEditionId
        Add-DevConfigNote -Message "Windows Sandbox and Hyper-V need Windows Pro, and this edition is $edition. Upgrade in Settings > System > Activation, then run setup again to turn them on."
    }

    $steps = @(
        foreach ($feature in $available) {
            New-DevConfigStep -Name ($feature.Label -replace '[^A-Za-z0-9]', '') -Description "Turn on $($feature.Label)." -BestEffort `
                -Check { param($Name) (Get-DevConfigOptionalFeatureState -Name $Name) -ne 'Disabled' } `
                -Apply { param($Name, $Label) Enable-DevConfigOptionalFeature -Name $Name -Label $Label } `
                -ArgumentList @($feature.Name, $feature.Label)
        }
    )
    Invoke-DevConfigSteps -Steps $steps
}
