<#
.SYNOPSIS
  MAGE: the complete setup for this PC in one run.

.DESCRIPTION
  Composes the other definitions instead of duplicating them: the full
  Windows Dev Config profile, then driver updates and Lenovo lighting, and
  WSL last so its restart happens after everything else. AI tooling
  (CUDA/PyTorch/llama.cpp/...) stays in the separate AI workloads.

  Workload definition read by dev-config.ps1.
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Invoke the definition directly: a recursive Get-DevConfigWorkload would run
# its validation inside this script scope and lose its script-scoped state.
$base = & (Join-Path $PSScriptRoot 'devconfig.ps1') -Action $Action

if ($Action -eq 'Uninstall') {
    $phases = @($base['Phases'])
} else {
    # WSL reboots, so it always stays last.
    $phases = @($base['Phases'] | Where-Object { $_.File -ne 'wsl.ps1' })
    if ($Action -eq 'Full') {
        $phases += @(
            @{ File = 'drivers.ps1'; Function = 'Invoke-DriverInventoryPhase'; Title = 'Driver inventory' }
            @{ File = 'drivers.ps1'; Function = 'Invoke-DriverUpdatePhase'; Title = 'Windows Update drivers' }
            @{ File = 'lighting.ps1'; Function = 'Invoke-LightingPhase'; Title = 'Lenovo lighting' }
            @{ File = 'drivers.ps1'; Function = 'Invoke-DriverVerifyPhase'; Title = 'Driver verification' }
        )
    }
    $phases += @($base['Phases'] | Where-Object { $_.File -eq 'wsl.ps1' })
}

@{
    Name             = 'MAGE'
    Actions          = @($base['Actions'])
    SetupNote        = 'one reboot expected along the way'
    UninstallWarning = $base['UninstallWarning']
    Notes            = @($base['Notes']) + @(
        'AI tooling (CUDA, PyTorch, llama.cpp, Foundry) is installed separately with the AI workloads.'
    )
    Phases           = $phases
}
