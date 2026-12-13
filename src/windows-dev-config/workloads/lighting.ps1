<#
.SYNOPSIS
  Lighting: hands Lenovo lighting panels to Windows Dynamic Lighting.

.DESCRIPTION
  Workload definition read by dev-config.ps1. It uses Lenovo's built-in WMI
  lighting interface, so Legion Space and Lenovo Vantage are not needed.
  Other machines are skipped with a note.
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

@{
    Name    = 'Lenovo Lighting'
    Actions = @('Full')
    Notes   = @(
        'Windows settings live in Settings > Personalization > Dynamic Lighting.'
        'Legion Space is not required and is never installed by this workload.'
    )
    Phases  = @(
        @{
            File     = 'lighting.ps1'
            Function = 'Invoke-LightingPhase'
            Title    = 'Dynamic Lighting bridge'
        }
    )
}
