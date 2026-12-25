<#
.SYNOPSIS
  Installs Starship and initializes it in the PowerShell 7 profile.

.DESCRIPTION
  Custom phase for the terminal-dev workload (dev-profile-full.ps1). Starship
  replaces Oh My Posh: same cross-shell prompt, single binary, config at
  ~/.config/starship.toml. Idempotent via the step runner's check/apply/verify.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:StarshipPackageId = 'Starship.Starship'

# Mirrors the gate used by the Oh My Posh profile block: prompt only in
# Windows Terminal or non-elevated shells.
$Script:StarshipInitCommand = @'
$(if (Get-Command 'starship' -ErrorAction SilentlyContinue) {
  starship init powershell
  # Set output encoding to UTF-8
  [Console]::OutputEncoding =[System.Text.Encoding]::UTF8
  # Set input encoding to UTF-8 (for reading user input with non-ASCII chars)
  [Console]::InputEncoding =[System.Text.Encoding]::UTF8
})
'@

function Get-DevConfigStarshipProfileBlock {
    $block = ("$Script:StarshipInitCommand".TrimEnd() + "`n | Invoke-Expression`n") -replace "`r`n", "`n"
    $gate = @'
$useStarship = [bool]$env:WT_SESSION
if (-not $useStarship) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $useStarship = -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally {
        $identity.Dispose()
    }
}
if ($useStarship) {
'@
    return ($gate -replace "`r`n", "`n") + "`n" + $block + "}`n"
}

function Get-DevConfigStarshipProfilePath {
    $pwsh = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
    if (-not $pwsh) { return $null }
    return & $pwsh.Source -NoProfile -Command '$PROFILE'
}

function Test-DevConfigStarshipProfileConfigured {
    $profilePath = Get-DevConfigStarshipProfilePath
    if (-not $profilePath -or -not (Test-Path -LiteralPath $profilePath)) { return $false }
    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    return $content.Contains((Get-DevConfigStarshipProfileBlock))
}

function Set-DevConfigStarshipProfile {
    $profilePath = Get-DevConfigStarshipProfilePath
    if (-not $profilePath) {
        throw 'pwsh.exe not found; install the PowerShell package first.'
    }
    $profileDir = Split-Path -Parent $profilePath
    if (-not (Test-Path -LiteralPath $profileDir)) {
        New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    }

    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    $desiredBlock = Get-DevConfigStarshipProfileBlock

    if ($content.Contains($desiredBlock)) { return }
    if ($content -and -not $content.EndsWith("`n")) { $content += "`n" }
    $content += $desiredBlock

    Write-DevConfigTextFile -Path $profilePath -Content $content
    Write-Host "Configured Starship init in $profilePath"
}

function Get-DevConfigStarshipConfigPath {
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config\starship.toml'
}

function Test-DevConfigStarshipConfigPresent {
    Test-Path -LiteralPath (Get-DevConfigStarshipConfigPath) -PathType Leaf
}

function Set-DevConfigStarshipConfig {
    $configPath = Get-DevConfigStarshipConfigPath
    if (Test-Path -LiteralPath $configPath) { return }  # never clobber a user's config

    $dir = Split-Path -Parent $configPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    # Same minimal config the WSL comfort shell writes.
    $config = @'
add_newline = false

[character]
success_symbol = "[➜](bold green)"
error_symbol = "[➜](bold red)"

[directory]
truncation_length = 4
truncate_to_repo = false
'@
    Write-DevConfigTextFile -Path $configPath -Content ($config -replace "`r`n", "`n")
    Write-Host "Wrote $configPath"
}

function Invoke-StarshipPhase {
    if ($Script:DevConfigAction -eq 'Uninstall') {
        # Starship removal itself is a package operation; here we only strip the
        # managed profile block and leave the user config in place.
        $steps = @(
            New-DevConfigStep -Name 'StarshipProfileCleanup' -Description 'Remove managed Starship profile initialization' -BestEffort `
                -Check { -not (Test-DevConfigStarshipProfileConfigured) } `
                -Apply {
                    $profilePath = Get-DevConfigStarshipProfilePath
                    if (-not $profilePath -or -not (Test-Path -LiteralPath $profilePath)) { return }
                    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
                    $block = Get-DevConfigStarshipProfileBlock
                    if ($content.Contains($block)) {
                        Write-DevConfigTextFile -Path $profilePath -Content ($content.Replace($block, ''))
                    }
                }
        )
        Invoke-DevConfigSteps -Steps $steps
        return
    }

    $steps = @(
        New-DevConfigStep -Name 'StarshipPackage' -Description 'Install Starship (winget)' `
            -Check { (Get-DevConfigWingetPackageState -Id $Script:StarshipPackageId).State -eq 'Current' } `
            -Apply {
                Ensure-DevConfigWingetPackage -Id $Script:StarshipPackageId -DisableInteractivity
            }
        New-DevConfigStep -Name 'StarshipConfig' -Description 'Write default starship.toml (only if absent)' -BestEffort `
            -Check { Test-DevConfigStarshipConfigPresent } `
            -Apply { Set-DevConfigStarshipConfig }
        New-DevConfigStep -Name 'StarshipProfile' -Description 'Add Starship init to the PowerShell 7 profile' -BestEffort `
            -Check { Test-DevConfigStarshipProfileConfigured } `
            -Apply { Set-DevConfigStarshipProfile }
    )

    Invoke-DevConfigSteps -Steps $steps
}
