<#
.SYNOPSIS
  PowerShell tooling without VS Code: pwsh 7 + PSScriptAnalyzer rules.

.DESCRIPTION
  Custom workload for dev-profile-full.ps1. Mirrors workloads\powershell.ps1
  minus the 'VSCode' package and the vscode-extensions phase; keeps the
  powershell-analyzer phase (it writes PSScriptAnalyzer settings that the
  terminal PSScriptAnalyzer tooling also reads where applicable).
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

@{
    Name    = 'PowerShell (terminal)'
    Actions = @('Full')
    Notes   = @(
        'Open a new terminal so pwsh is on PATH.'
        'Start PowerShell with: pwsh'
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
            Parameters = @{ Packages = @('PowerShell') }
        }
        @{
            File     = 'powershell-analyzer.ps1'
            Function = 'Invoke-PowerShellAnalyzerPhase'
            Title    = 'PSScriptAnalyzer settings'
        }
    )
}
