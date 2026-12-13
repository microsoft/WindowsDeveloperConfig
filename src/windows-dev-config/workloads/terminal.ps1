<#
.SYNOPSIS
  TERMINAL: a complete command-line-only setup for this PC.

.DESCRIPTION
  Composes MAGO and then drops the GUI applications and their phases: no
  VS Code, PowerToys, or Edge tweaks. Every language toolchain, the OpenCode
  and oh-my-pi CLIs, Starship, WSL, drivers, and Lenovo lighting stay.
  Windows Terminal itself is kept because it is the terminal host.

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
$base = & (Join-Path $PSScriptRoot 'mago.ps1') -Action $Action

# Command-line only: GUI applications and the phases that only serve them.
$guiPackages = @('VSCode', 'PowerToys')
$guiPhases = @('vscode-extensions.ps1', 'powershell-analyzer.ps1', 'edge.ps1')

$phases = @($base['Phases'] | Where-Object { $_.File -notin $guiPhases })
foreach ($phase in $phases) {
    if ($phase.ContainsKey('Parameters') -and $phase.Parameters.ContainsKey('Packages')) {
        $phase.Parameters.Packages = @($phase.Parameters.Packages | Where-Object { $_ -notin $guiPackages })
    }
    # A terminal-first setup wants both local model endpoints and cloud providers ready.
    if ($phase.File -eq 'opencode.ps1') {
        $phase.Parameters = @{ IncludeProviders = $true }
    }
}

@{
    Name             = 'TERMINAL'
    Actions          = @($base['Actions'])
    SetupNote        = 'one reboot expected along the way'
    UninstallWarning = $base['UninstallWarning']
    Notes            = @($base['Notes']) + @(
        'Command-line only: VS Code, PowerToys, and Edge tweaks are not installed. Windows Terminal is kept as the terminal host.'
        'OpenCode is configured for local models (llama-app on 127.0.0.1:9931, llama.cpp on 127.0.0.1:9999) and cloud providers that read API keys from environment variables.'
    )
    Phases           = $phases
}
