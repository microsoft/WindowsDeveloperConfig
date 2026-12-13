$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The MAGE profile ends with the agent tooling on PATH.
foreach ($tool in 'starship', 'opencode', 'omp') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "$tool is missing after the MAGE setup."
    }
}

Write-Output 'MAGE ready'
