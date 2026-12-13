<#
.SYNOPSIS
  Configures Oh My Posh initialization in the PowerShell 7 profile.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Exact text is needed to recognize existing setup blocks.
$Script:OhMyPoshInitCommand = @'
$(if (Get-Command 'oh-my-posh' -ErrorAction SilentlyContinue) { 
  oh-my-posh init pwsh
  # Set output encoding to UTF-8
  [Console]::OutputEncoding =[System.Text.Encoding]::UTF8
  # Set input encoding to UTF-8 (for reading user input with non-ASCII chars)
  [Console]::InputEncoding =[System.Text.Encoding]::UTF8
})
'@

$Script:StarshipInitCommand = @'
$(if (Get-Command 'starship' -ErrorAction SilentlyContinue) {
  starship init powershell
})
'@

# Prompt blocks only run in Windows Terminal or a non-elevated shell.
$Script:PromptGate = @'
$usePosh = [bool]$env:WT_SESSION
if (-not $usePosh) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $usePosh = -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally {
        $identity.Dispose()
    }
}
if ($usePosh) {
'@

$Script:StarshipManagedHeader = '# Managed by Windows Dev Config. Delete this file to take over the prompt configuration.'

function Get-DevConfigStarshipConfigContent {
    $toml = @'
add_newline = false
command_timeout = 1000
scan_timeout = 30

format = """
$username$hostname$directory$git_branch$git_status$nodejs$python$rust$golang$java$php$dotnet$docker_context$cmd_duration$status$character"""

[username]
show_always = false
style_user = "bold yellow"
style_root = "bold red"
format = "[$user]($style) "

[hostname]
ssh_only = true
format = "on [$hostname](bold blue) "

[directory]
truncation_length = 4
truncate_to_repo = false
style = "bold cyan"
read_only_style = "bold red"
read_only = " [locked]"
format = "[$path]($style)[$read_only]($read_only_style) "

[git_branch]
symbol = "on "
style = "bold purple"
format = "[$symbol$branch]($style) "

[git_status]
style = "bold red"
format = "[$all_status$ahead_behind]($style)"

[nodejs]
symbol = "node "
style = "bold green"
format = "[$symbol($version)]($style) "

[python]
symbol = "py "
style = "bold yellow"
format = "[$symbol($version)]($style) "

[rust]
symbol = "rs "
style = "bold red"
format = "[$symbol($version)]($style) "

[golang]
symbol = "go "
style = "bold cyan"
format = "[$symbol($version)]($style) "

[java]
symbol = "java "
style = "bold red"
format = "[$symbol($version)]($style) "

[php]
symbol = "php "
style = "bold magenta"
format = "[$symbol($version)]($style) "

[dotnet]
symbol = "net "
style = "bold blue"
format = "[$symbol($version)]($style) "

[docker_context]
style = "bold blue"
format = "docker:[$context]($style) "

[cmd_duration]
min_time = 2000
format = "took [$duration]($style) "
style = "bold yellow"

[status]
style = "bold red"
symbol = "[x] "
success_symbol = ""
format = "[$symbol$status]($style) "

[character]
success_symbol = "[➜](bold green)"
error_symbol = "[➜](bold red)"
vimcmd_symbol = "[❮](bold green)"
'@
    return ((($Script:StarshipManagedHeader + "`n" + $toml)) -replace "`r`n", "`n").TrimEnd() + "`n"
}

function Get-DevConfigOhMyPoshProfileBlock {
    $block = "$Script:OhMyPoshInitCommand`n | Invoke-Expression`n" -replace "`r`n", "`n"
    return ($Script:PromptGate -replace "`r`n", "`n") + "`n" + $block + "}`n"
}

function Get-DevConfigStarshipProfileBlock {
    $block = "$Script:StarshipInitCommand`n | Invoke-Expression`n" -replace "`r`n", "`n"
    return ($Script:PromptGate -replace "`r`n", "`n") + "`n" + $block + "}`n"
}

function Get-DevConfigPwshProfilePath {
    $pwsh = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
    if (-not $pwsh) {
        return $null
    }
    # Ask pwsh for $PROFILE so the path follows the installed shell.
    return & $pwsh.Source -NoProfile -Command '$PROFILE'
}

function Get-DevConfigProfileAst {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Content, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "The PowerShell profile could not be parsed and was left unchanged: $($parseErrors[0].Message)"
    }
    return $ast
}

function Test-DevConfigOhMyPoshInitPresent {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )
    $ast = Get-DevConfigProfileAst -Content $Content
    return $null -ne $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -match '(^|[\\/])oh-my-posh(?:\.exe)?$' -and
            $node.CommandElements.Count -gt 1 -and
            $node.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $node.CommandElements[1].Value -eq 'init'
    }, $true)
}

function Test-DevConfigOhMyPoshProfileConfigured {
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        return $false
    }
    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    $desiredBlock = Get-DevConfigOhMyPoshProfileBlock
    return $content.Contains($desiredBlock) -and
        -not (Test-DevConfigOhMyPoshInitPresent -Content $content.Replace($desiredBlock, ''))
}

function Set-DevConfigOhMyPoshProfile {
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        throw 'pwsh.exe not found; install the PowerShell package first.'
    }

    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    $legacyBlock = "$Script:OhMyPoshInitCommand`n | Invoke-Expression`n" -replace "`r`n", "`n"
    $desiredBlock = Get-DevConfigOhMyPoshProfileBlock

    $managedBlock = if ($content.Contains($desiredBlock)) { $desiredBlock } else { $legacyBlock }
    if (Test-DevConfigOhMyPoshInitPresent -Content $content.Replace($managedBlock, '')) {
        throw 'Oh My Posh initialization outside the setup block was left unchanged. Adjust it manually to run only in Windows Terminal or non-elevated shells.'
    }

    if ($content.Contains($desiredBlock)) {
        return
    } elseif ($content.Contains($legacyBlock)) {
        $content = $content.Replace($legacyBlock, $desiredBlock)
    } else {
        if ($content -and -not $content.EndsWith("`n")) {
            $content += "`n"
        }
        $content += $desiredBlock
    }

    Write-DevConfigTextFile -Path $profilePath -Content $content
    Write-Host "Configured Oh My Posh init in $profilePath"
}

function Remove-DevConfigOhMyPoshProfile {
    param(
        [switch] $CheckOnly
    )
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        $profilePath = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Microsoft.PowerShell_profile.ps1'
    }
    $original = [string](Read-DevConfigTextFile -Path $profilePath)
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($original, [ref]$tokens, [ref]$parseErrors)
    $content = $original
    $blocks = @(
        Get-DevConfigOhMyPoshProfileBlock
        "$Script:OhMyPoshInitCommand`n | Invoke-Expression`n" -replace "`r`n", "`n"
    )
    $blocks += @($blocks | ForEach-Object { $_.Replace("`n", "`r`n") })
    if ($ast.EndBlock) {
        # Match only top-level setup blocks, not examples in strings or custom functions.
        foreach ($statement in @($ast.EndBlock.Statements | Sort-Object { $_.Extent.StartOffset } -Descending)) {
            $start = $statement.Extent.StartOffset
            foreach ($block in $blocks) {
                if ($original.Substring($start).StartsWith($block, [StringComparison]::Ordinal)) {
                    $content = $content.Remove($start, $block.Length)
                    break
                }
            }
        }
    }
    # Validate after removing setup blocks, whose leading-pipe syntax requires PowerShell 7.
    [void](Get-DevConfigProfileAst -Content $content)
    if ($CheckOnly) {
        return $content -eq $original
    }
    if ($content -ne $original) {
        Write-DevConfigTextFile -Path $profilePath -Content $content
    }
}

function Test-DevConfigStarshipInitPresent {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )
    $ast = Get-DevConfigProfileAst -Content $Content
    return $null -ne $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -match '(^|[\\/])starship(?:\.exe)?$' -and
            $node.CommandElements.Count -gt 1 -and
            $node.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $node.CommandElements[1].Value -eq 'init'
    }, $true)
}

function Test-DevConfigStarshipProfileConfigured {
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        return $false
    }
    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    $desiredBlock = Get-DevConfigStarshipProfileBlock
    return $content.Contains($desiredBlock) -and
        -not (Test-DevConfigStarshipInitPresent -Content $content.Replace($desiredBlock, ''))
}

function Set-DevConfigStarshipProfile {
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        throw 'pwsh.exe not found; install the PowerShell package first.'
    }

    $content = [string](Read-DevConfigTextFile -Path $profilePath) -replace "`r`n", "`n"
    $desiredBlock = Get-DevConfigStarshipProfileBlock
    if (Test-DevConfigStarshipInitPresent -Content $content.Replace($desiredBlock, '')) {
        throw 'Starship initialization outside the setup block was left unchanged. Adjust it manually to run only in Windows Terminal or non-elevated shells.'
    }
    if ($content.Contains($desiredBlock)) {
        return
    }

    if ($content -and -not $content.EndsWith("`n")) {
        $content += "`n"
    }
    $content += $desiredBlock
    Write-DevConfigTextFile -Path $profilePath -Content $content
    Write-Host "Configured Starship init in $profilePath"
}

function Remove-DevConfigStarshipProfile {
    param(
        [switch] $CheckOnly
    )
    $profilePath = Get-DevConfigPwshProfilePath
    if (-not $profilePath) {
        $profilePath = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Microsoft.PowerShell_profile.ps1'
    }
    $original = [string](Read-DevConfigTextFile -Path $profilePath)
    $content = $original
    $blocks = @(Get-DevConfigStarshipProfileBlock)
    $blocks += @($blocks | ForEach-Object { $_.Replace("`n", "`r`n") })
    $ast = Get-DevConfigProfileAst -Content $original
    if ($ast.EndBlock) {
        # Match only top-level setup blocks, not examples in strings or custom functions.
        foreach ($statement in @($ast.EndBlock.Statements | Sort-Object { $_.Extent.StartOffset } -Descending)) {
            $start = $statement.Extent.StartOffset
            foreach ($block in $blocks) {
                if ($original.Substring($start).StartsWith($block, [StringComparison]::Ordinal)) {
                    $content = $content.Remove($start, $block.Length)
                    break
                }
            }
        }
    }
    [void](Get-DevConfigProfileAst -Content $content)
    if ($CheckOnly) {
        return $content -eq $original
    }
    if ($content -ne $original) {
        Write-DevConfigTextFile -Path $profilePath -Content $content
    }
}

function Get-DevConfigStarshipConfigPath {
    if ([string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        throw 'USERPROFILE is not set; the Starship configuration cannot be located.'
    }
    return (Join-Path $env:USERPROFILE '.config\starship.toml')
}

function Test-DevConfigStarshipConfig {
    $path = Get-DevConfigStarshipConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        return $false
    }
    $content = ([string](Read-DevConfigTextFile -Path $path)) -replace "`r`n", "`n"
    # A user-owned config is never replaced.
    if (-not $content.StartsWith($Script:StarshipManagedHeader)) {
        return $true
    }
    return $content -eq (Get-DevConfigStarshipConfigContent)
}

function Set-DevConfigStarshipConfig {
    $path = Get-DevConfigStarshipConfigPath
    if (Test-Path -LiteralPath $path) {
        $content = [string](Read-DevConfigTextFile -Path $path)
        if (-not $content.StartsWith($Script:StarshipManagedHeader)) {
            Write-Host "Keeping your existing $path"
            return
        }
    }
    Write-DevConfigTextFile -Path $path -Content (Get-DevConfigStarshipConfigContent)
    Write-Host "Wrote the Starship prompt configuration to $path"
}

function Invoke-PowerShellProfilePhase {
    if ($Script:DevConfigAction -eq 'Uninstall') {
        $steps = @(
            New-DevConfigStep -Name 'OhMyPoshProfileCleanup' -Description 'Remove managed Oh My Posh profile initialization' -BestEffort `
                -Check { Remove-DevConfigOhMyPoshProfile -CheckOnly } `
                -Apply { Remove-DevConfigOhMyPoshProfile }
            New-DevConfigStep -Name 'StarshipProfileCleanup' -Description 'Remove managed Starship profile initialization' -BestEffort `
                -Check { Remove-DevConfigStarshipProfile -CheckOnly } `
                -Apply { Remove-DevConfigStarshipProfile }
        )
        Invoke-DevConfigSteps -Steps $steps
        return
    }

    # BestEffort keeps prompt customization from blocking later phases.
    # Oh My Posh stays installed; only its managed profile block is retired.
    $steps = @(
        New-DevConfigStep -Name 'OhMyPoshProfileCleanup' -Description 'Remove managed Oh My Posh profile initialization' -BestEffort `
            -Check { Remove-DevConfigOhMyPoshProfile -CheckOnly } `
            -Apply { Remove-DevConfigOhMyPoshProfile }
        New-DevConfigStep -Name 'StarshipProfile' -Description 'Add Starship init to the PowerShell 7 profile' -BestEffort `
            -Check { Test-DevConfigStarshipProfileConfigured } `
            -Apply { Set-DevConfigStarshipProfile }
        New-DevConfigStep -Name 'StarshipConfig' -Description 'Configure the Starship prompt' -BestEffort `
            -Check { Test-DevConfigStarshipConfig } `
            -Apply { Set-DevConfigStarshipConfig }
    )

    Invoke-DevConfigSteps -Steps $steps
}
