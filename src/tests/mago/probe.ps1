$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The MAGO profile ends with the agent tooling on PATH.
foreach ($tool in 'starship', 'opencode', 'omp') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "$tool is missing after the MAGO setup."
    }
}

Write-Output 'MAGO ready'
