$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The TERMINAL profile ends with the agent tooling on PATH.
foreach ($tool in 'starship', 'opencode', 'omp') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "$tool is missing after the TERMINAL setup."
    }
}

Write-Output 'TERMINAL ready'
