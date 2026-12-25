<#
.SYNOPSIS
  Rust toolchain phase for the terminal-only profile: GNU toolchain, no Visual Studio.

.DESCRIPTION
  Custom phase for rust-cli.ps1 (dev-profile-full.ps1). The stock rust workload
  pulls Visual Studio Community + MSVC desktop workloads for the msvc toolchain's
  linker. This phase instead installs stable-x86_64-pc-windows-gnu, which ships
  its own MinGW linker -- fully terminal, no IDE or Build Tools required.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:RustGnuToolchain = 'stable-x86_64-pc-windows-gnu'

function Test-DevConfigRustGnuToolchain {
    if (-not (Get-Command 'rustup' -CommandType Application -ErrorAction SilentlyContinue)) {
        return $false
    }
    $r = Invoke-DevConfigNativeCommand -FilePath 'rustup' -Arguments @('toolchain', 'list')
    return $r.ExitCode -eq 0 -and $r.Output -match "(?im)^$([regex]::Escape($Script:RustGnuToolchain))\s+\((?:[^)]*,\s*)?default\)\s*$"
}

function Set-DevConfigRustGnuToolchain {
    if (-not (Get-Command 'rustup' -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'rustup is not on PATH yet, so the Rust toolchain cannot be installed. Re-run once Rustup is in place.'
    }
    $r = Invoke-DevConfigNativeCommand -FilePath 'rustup' -Arguments @('toolchain', 'install', $Script:RustGnuToolchain)
    if ($r.ExitCode -ne 0) {
        Write-Host $r.Output
        throw "rustup toolchain install $($Script:RustGnuToolchain) failed with exit code $($r.ExitCode)"
    }
    $r = Invoke-DevConfigNativeCommand -FilePath 'rustup' -Arguments @('default', $Script:RustGnuToolchain)
    if ($r.ExitCode -ne 0) {
        Write-Host $r.Output
        throw "rustup default $($Script:RustGnuToolchain) failed with exit code $($r.ExitCode)"
    }
}

function Invoke-RustGnuToolchainPhase {
    if ($Script:DevConfigAction -eq 'Uninstall') {
        throw 'The Rust toolchain phase has no cleanup steps yet, so no workload can include it in Uninstall.'
    }

    Show-DevConfigPhaseHeader

    $steps = @(
        New-DevConfigStep -Name 'RustGnuToolchain' -Description "Install and default $($Script:RustGnuToolchain) (no Visual Studio needed)" `
            -Check { Test-DevConfigRustGnuToolchain } `
            -Apply { Set-DevConfigRustGnuToolchain }
    )

    Invoke-DevConfigSteps -Steps $steps
}
