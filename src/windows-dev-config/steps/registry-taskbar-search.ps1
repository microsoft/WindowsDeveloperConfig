<#
.SYNOPSIS
  Taskbar, Start, Search, notifications, and Widget service registry tweaks.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-RegistryTaskbarSearchPhase {
    # The settings, and which actions apply or reset them, are in definitions.json.
    Invoke-DevConfigSteps -Steps @(New-DevConfigDefinedRegistrySteps)
}
