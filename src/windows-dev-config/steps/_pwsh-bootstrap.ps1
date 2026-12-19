<#
.SYNOPSIS
  Selects the PowerShell host for setup or cleanup.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# -Skip with either id declines PowerShell 7, so no step or relaunch may install it; an existing copy is still used.
$Script:DevConfigPwshSkipIds = @('prerequisites/PowerShell7', 'Microsoft.PowerShell')

function Get-DevConfigPwshExe {
    # Setup runs this host elevated, so only admin-owned installs count: the MSI under Program Files or the Store
    # package under Program Files\WindowsApps. A pwsh.exe on PATH, or a running copy anywhere else, could be one a
    # standard user put there.
    $roots = @(Get-DevConfigProgramFilesRoots)
    $isTrusted = {
        param([string] $Path)
        $full = [IO.Path]::GetFullPath($Path)
        foreach ($root in $roots) {
            if ($full.StartsWith("$root\PowerShell\7\", [StringComparison]::OrdinalIgnoreCase) -or
                $full.StartsWith("$root\WindowsApps\Microsoft.PowerShell_", [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        return $false
    }

    if ($PSVersionTable.PSEdition -eq 'Core' -and $PSVersionTable.PSVersion.Major -ge 7) {
        $candidate = Join-Path $PSHOME 'pwsh.exe'
        if ((& $isTrusted $candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }

    foreach ($root in $roots) {
        $candidate = Join-Path $root 'PowerShell\7\pwsh.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }

    if (Get-Command 'Get-AppxPackage' -ErrorAction SilentlyContinue) {
        foreach ($package in @(Get-AppxPackage -Name Microsoft.PowerShell -ErrorAction Stop |
            Sort-Object { [version]$_.Version } -Descending)) {
            if (-not $package.InstallLocation -or ([version]$package.Version).Major -lt 7) { continue }
            $candidate = Join-Path $package.InstallLocation 'pwsh.exe'
            if ((& $isTrusted $candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
        }
    }

    return $null
}

function Test-DevConfigHasPwsh {
    [bool](Get-DevConfigPwshExe)
}

function Install-DevConfigPwshBootstrap {
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            # The timeout keeps early bootstrap visible if winget waits without producing output.
            Invoke-DevConfigProcess -FilePath 'winget.exe' -NoNewWindow -TimeoutSeconds 600 -Arguments @(
                'install', '--id', 'Microsoft.PowerShell', '--source', 'winget', '--silent',
                '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
            ) | Out-Null
        } catch {
            Write-Verbose "winget install Microsoft.PowerShell attempt ${attempt}: $($_.Exception.Message)"
        }
        Update-DevConfigSessionPath
        if (Test-DevConfigHasPwsh) {
            return
        }
        Start-Sleep -Seconds 5
    }
}

function Invoke-DevConfigEnsurePwsh {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $Resumed,
        [switch] $AllowUnsigned,
        [switch] $Progress,
        [switch] $NoWait,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart,
        [ValidateSet('All', 'Machine', 'User')] [string] $Scope = 'All',
        [string] $RunId,
        [switch] $RelayMachineProgress
    )

    if ($PSVersionTable.PSEdition -eq 'Core' -and $PSVersionTable.PSVersion.Major -ge 7) {
        return
    }

    $pwsh = Get-DevConfigPwshExe
    # Installing PowerShell 7 is the machine phase's job; the user phase uses it when it's there.
    if (-not $pwsh -and $Scope -eq 'User') {
        return
    }
    if (-not $pwsh -and @($Skip | Where-Object { $Script:DevConfigPwshSkipIds -contains $_ }).Count -gt 0) {
        Write-Host 'PowerShell 7 was left out with -Skip, so setup carries on with Windows PowerShell.' -ForegroundColor DarkGray
        return
    }
    if (-not $pwsh) {
        Write-Host ''
        Write-Host 'Installing PowerShell 7 first -- WinGet is more reliable on it than on Windows PowerShell.' -ForegroundColor Yellow
        Write-Host '(One-time. Takes about a minute.)' -ForegroundColor DarkGray
        Install-DevConfigPwshBootstrap
        $pwsh = Get-DevConfigPwshExe
    }

    if (-not $pwsh) {
        Write-Host 'Could not install PowerShell 7 -- carrying on with Windows PowerShell.' -ForegroundColor Yellow
        return
    }

    Write-Host 'Switching this setup over to PowerShell 7...' -ForegroundColor DarkCyan
    $relaunchArgs = Get-DevConfigRelaunchArguments -ScriptPath $ScriptPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -Progress:$Progress -NoWait:$NoWait -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart -Scope $Scope -RunId $RunId -RelayMachineProgress:$RelayMachineProgress
    $proc = Start-Process -FilePath $pwsh -ArgumentList $relaunchArgs -Wait -NoNewWindow -PassThru

    # The relaunch performs the setup work, so this Windows PowerShell process exits with its code.
    exit $proc.ExitCode
}

function Invoke-DevConfigEnsureCleanupShell {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $AllowUnsigned,
        [switch] $Progress,
        [switch] $NoWait,
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart
    )
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        return
    }

    # Cleanup needs the Appx cmdlets and removes PowerShell 7 itself.
    Write-Host 'Switching cleanup to Windows PowerShell...' -ForegroundColor DarkCyan
    $shell = Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = Get-DevConfigRelaunchArguments -ScriptPath $ScriptPath -AllowUnsigned:$AllowUnsigned -Progress:$Progress -NoWait:$NoWait -Action Uninstall -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart
    $proc = Start-Process -FilePath $shell -ArgumentList $arguments -Wait -PassThru
    exit $proc.ExitCode
}
