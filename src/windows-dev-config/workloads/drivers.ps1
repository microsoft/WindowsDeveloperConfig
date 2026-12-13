<#
.SYNOPSIS
  Drivers: device inventory plus Windows Update driver updates applied in dependency order.

.DESCRIPTION
  Workload definition read by dev-config.ps1. The phase file under steps\ does
  the work: it inventories devices, installs offered driver updates from
  firmware and chipset down to peripherals, and verifies the result.
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

@{
    Name      = 'Drivers'
    Actions   = @('Full')
    SetupNote = 'a restart may be needed'
    Notes     = @(
        'Restart when the summary asks so the driver changes finish.'
        'Windows Update only offers Microsoft-signed drivers; vendor apps add newer optional releases.'
    )
    Phases    = @(
        @{
            File     = 'drivers.ps1'
            Function = 'Invoke-DriverInventoryPhase'
            Title    = 'Driver inventory'
        }
        @{
            File     = 'drivers.ps1'
            Function = 'Invoke-DriverUpdatePhase'
            Title    = 'Windows Update drivers'
        }
        @{
            File     = 'drivers.ps1'
            Function = 'Invoke-DriverVerifyPhase'
            Title    = 'Verification'
        }
    )
}
