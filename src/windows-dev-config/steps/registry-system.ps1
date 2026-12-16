<#
.SYNOPSIS
  System-level developer settings: Sudo, Developer Mode, long path support, Remote Desktop.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-RegistrySystemPhase {
    # The settings, and which actions apply them, are in definitions.json.
    Invoke-DevConfigSteps -Steps @(New-DevConfigDefinedRegistrySteps)
}
