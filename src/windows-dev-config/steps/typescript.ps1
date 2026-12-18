<#
.SYNOPSIS
  Installs or verifies the global TypeScript compiler.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Test-DevConfigTypeScriptCompiler {
    return Test-DevConfigUserTool -Name 'tsc'
}

function Set-DevConfigTypeScriptCompiler {
    $result = Invoke-DevConfigUserTool -Name 'npm' `
        -Arguments @('install', '--global', '--no-fund', '--no-audit', 'typescript') `
        -TimeoutSeconds 1800
    if ($result.ExitCode -ne 0) {
        Write-Host $result.Output
        throw "npm failed to install TypeScript (exit code $($result.ExitCode))."
    }
    if (-not (Test-DevConfigTypeScriptCompiler)) {
        throw 'npm reported success, but the TypeScript compiler is not available on PATH.'
    }
}

function Invoke-TypeScriptPhase {
    Show-DevConfigPhaseHeader
    Invoke-DevConfigSteps -Steps @(
        New-DevConfigOperation -Name 'TypeScriptCompiler' -Install (New-DevConfigStep -Name 'TypeScriptCompiler' -PackageIds 'OpenJS.NodeJS.LTS' `
                -Check { Test-DevConfigTypeScriptCompiler } `
                -Apply { Set-DevConfigTypeScriptCompiler })
    )
}
