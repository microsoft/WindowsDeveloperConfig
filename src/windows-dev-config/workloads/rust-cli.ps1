<#
.SYNOPSIS
  Rust without Visual Studio: rustup + the GNU toolchain (MinGW linker).

.DESCRIPTION
  Custom workload for dev-profile-full.ps1. The stock rust workload installs
  Visual Studio Community + the MSVC C++ desktop workload (multi-GB IDE). This
  variant installs rustup and defaults to stable-x86_64-pc-windows-gnu via
  steps\rust-gnu.ps1, which needs no Visual Studio or Build Tools.
#>

[CmdletBinding()]
param(
    [string] $Action = 'Full'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

@{
    Name    = 'Rust (terminal, GNU toolchain)'
    Actions = @('Full')
    Notes   = @(
        'Open a new terminal so rustc and cargo are on PATH.'
        'Create a project with: cargo new myapp'
        'Toolchain: x86_64-pc-windows-gnu (no MSVC/Visual Studio required).'
        'If a crate needs MSVC later: rustup toolchain install stable-msvc'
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
            Parameters = @{ Packages = @('PowerShell', 'Rustup') }
        }
        @{
            File     = 'rust-gnu.ps1'
            Function = 'Invoke-RustGnuToolchainPhase'
            Title    = 'Rust toolchain (GNU)'
        }
    )
}
