<#
.SYNOPSIS
  SQL tooling without IDEs: SQL Server Developer + sqlcmd + SSMS.

.DESCRIPTION
  Custom workload for dev-profile-full.ps1. Mirrors workloads\sql.ps1 minus
  'VSCode' and the vscode-extensions phase (no ms-mssql extension).
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

@{
    Name    = 'SQL Developer (terminal)'
    Actions = @('Full')
    Notes   = @(
        'Open a new terminal so sqlcmd is on PATH.'
        'Connect to a local server with: sqlcmd -S localhost -E'
    )
    Phases  = @(
        @{
            File     = 'prerequisites.ps1'
            Function = 'Invoke-PrerequisitesPhase'
            Title    = 'Getting ready'
        }
        @{
            File       = 'packages.ps1'
            Function   = 'Invoke-PackagesPhase'
            Title      = 'Packages'
            Parameters = @{ Packages = @('PowerShell', 'Sqlcmd', 'SQLServerDeveloper', 'SSMS') }
        }
    )
}
