<#
.SYNOPSIS
  Microsoft Edge policy tweaks: blank new tab page, no first-run experience.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Invoke-EdgePhase {
    # The settings, and which actions apply or reset them, are in definitions.json.
    Invoke-DevConfigSteps -Steps @()
}
