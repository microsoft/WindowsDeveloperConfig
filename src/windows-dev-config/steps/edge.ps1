<#
.SYNOPSIS
  Microsoft Edge policy tweaks: blank new tab page, no first-run experience.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-EdgePhase {
    # The Edge policies, and which actions apply them, are in definitions.json.
    Invoke-DevConfigSteps -Steps @(New-DevConfigDefinedRegistrySteps)
}
