<#
.SYNOPSIS
  Shared helpers for PATH refresh, TLS, native process execution, and UTF-8 text I/O.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-DevConfigPathValue {
    param(
        [Parameter(Mandatory)] [ValidateSet('Machine', 'User')] [string] $Scope
    )
    return [Environment]::GetEnvironmentVariable('Path', $Scope)
}

# dev-config.ps1 sets $Script:DevConfigMachinePathOnly. Elevated for the signed-in user, it then searches only machine
# PATH folders that only administrators can change, because anything found elsewhere would run as administrator.
# WinGet comes first from the App Installer package; per-user tools run as the user (Invoke-DevConfigUserTool).
# Elevated as SYSTEM or another administrator, that account's own user PATH stays, since the signed-in user can't change it.
function Update-DevConfigSessionPath {
    $machinePath = Get-DevConfigPathValue -Scope Machine
    $userPath    = Get-DevConfigPathValue -Scope User
    if ((Test-Path Variable:Script:DevConfigMachinePathOnly) -and $Script:DevConfigMachinePathOnly -and (Test-DevConfigIsAdmin)) {
        # Trim first: the checks below must not find commands in user folders.
        $machinePath = (@(([string]$machinePath) -split ';' | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and (Test-DevConfigAdminOnlyDirectory -Path $_)
        })) -join ';'
        $env:Path = $machinePath
        if (Test-DevConfigRunsForSignedInUser) {
            $userPath = $null
        }
        $winget = Get-DevConfigSystemToolPath -Name 'winget.exe'
        if ($winget) {
            $machinePath = [IO.Path]::GetDirectoryName($winget) + ';' + $machinePath
        }
    }
    # A missing per-user PATH is normal, so empty values are filtered before joining.
    $env:Path    = (@($machinePath, $userPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ';'
}
# Reads the raw user PATH so %VAR% entries and the value kind survive a rewrite.
function Get-DevConfigUserPathValue {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    if (-not $key) {
        return [pscustomobject]@{ Value = ''; Kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
    }
    try {
        if ($null -eq $key.GetValue('Path')) {
            return [pscustomobject]@{ Value = ''; Kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
        }
        return [pscustomobject]@{
            Value = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            Kind  = $key.GetValueKind('Path')
        }
    } finally {
        $key.Dispose()
    }
}

function Test-DevConfigUserPathEntry {
    param(
        [Parameter(Mandatory)] [string] $Directory
    )
    $target = $Directory.TrimEnd('\')
    $current = Get-DevConfigUserPathValue
    # Windows expands %VAR% entries only in a REG_EXPAND_SZ PATH; a REG_SZ PATH keeps them literal.
    $expand = $current.Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString
    foreach ($entry in ($current.Value -split ';')) {
        if (-not $entry) { continue }
        $resolved = if ($expand) { [Environment]::ExpandEnvironmentVariables($entry) } else { $entry }
        if ($resolved.TrimEnd('\') -eq $target) {
            return $true
        }
    }
    return $false
}

function Add-DevConfigUserPathEntry {
    param(
        [Parameter(Mandatory)] [string] $Directory
    )
    if (Test-DevConfigUserPathEntry -Directory $Directory) {
        return
    }
    $current = Get-DevConfigUserPathValue
    if ($current.Kind -notin @([Microsoft.Win32.RegistryValueKind]::String, [Microsoft.Win32.RegistryValueKind]::ExpandString)) {
        throw "The user PATH is stored as $($current.Kind), not a string, so $Directory was not added. Add it to PATH manually."
    }
    $entries = @($current.Value -split ';' | Where-Object { $_ }) + $Directory
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $key.SetValue('Path', ($entries -join ';'), $current.Kind)
    } finally {
        $key.Dispose()
    }

    # Explorer only rereads the environment for new processes after this broadcast.
    if (-not ('DevConfigEnvironmentBroadcast' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DevConfigEnvironmentBroadcast
{
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
}
'@
    }
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG
    [void][DevConfigEnvironmentBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

# PowerShell 7 puts the user's Documents module folder back on PSModulePath whenever a runspace opens (PackageManagement,
# [PowerShell]::Create()), so elevated setup resets it after each and before every phase. .NET calls only.
function Reset-DevConfigModulePath {
    $env:PSModulePath = [string]::Join(';', [string[]]@(
        [IO.Path]::Combine($PSHOME, 'Modules')
        if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
        [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
        [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
    ))
}

# Normalize native failures to exit codes so callers are not tied to shell-specific error behavior.
function Invoke-DevConfigNativeCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [ValidateRange(0, 86400)] [int] $TimeoutSeconds = 0
    )
    $invoke = {
        param($FilePath, $Arguments)
        # A new runspace starts with the user's module folder again; reset it before any cmdlet runs.
        $env:PSModulePath = [string]::Join(';', [string[]]@(
            [IO.Path]::Combine($PSHOME, 'Modules')
            if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
            [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
            [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
        ))
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        $previousExitCode = if (Test-Path Variable:global:LASTEXITCODE) { $global:LASTEXITCODE } else { $null }
        Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
        try {
            $output = & $FilePath @Arguments 2>&1 | Out-String
            if (-not (Test-Path Variable:global:LASTEXITCODE)) {
                throw "Native command '$FilePath' did not launch successfully."
            }
            [pscustomobject]@{ ExitCode = $global:LASTEXITCODE; Output = $output }
        } finally {
            if ($null -ne $previousExitCode) {
                $global:LASTEXITCODE = $previousExitCode
            } else {
                Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }
    if ($TimeoutSeconds -eq 0) {
        return & $invoke $FilePath $Arguments
    }

    $pipeline = [PowerShell]::Create().AddScript($invoke.ToString()).AddArgument($FilePath).AddArgument($Arguments)
    try {
        $pending = $pipeline.BeginInvoke()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextProgress = 60
        while (-not $pending.IsCompleted) {
            if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $pipeline.Stop()
                throw [TimeoutException]::new("The command timed out and was stopped: $FilePath $($Arguments -join ' ').")
            }
            if ($timer.Elapsed.TotalSeconds -ge $nextProgress) {
                Write-Host "  still working -- $([int]$timer.Elapsed.TotalMinutes)m so far" -ForegroundColor DarkGray
                $nextProgress += 60
            }
            Start-Sleep -Milliseconds 500
        }
        $result = $pipeline.EndInvoke($pending)
        # A command that cannot start fails inside the runspace, not here; surface it like the in-process path does.
        if ($pipeline.Streams.Error.Count -gt 0) {
            throw $pipeline.Streams.Error[0].Exception
        }
        return $result
    } finally {
        Reset-DevConfigModulePath
        $pipeline.Dispose()
    }
}

function Invoke-DevConfigCleanupCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [int[]] $SuccessCodes = @(0),
        [switch] $Unelevated,
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    # As the user, the name resolves through the user's own PATH, not the elevated one.
    $result = if ($Unelevated) {
        Invoke-DevConfigUserTool -Name $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    } else {
        $command = Get-Command $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1
        Invoke-DevConfigNativeCommand -FilePath $command.Source -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }
    if ($null -eq $result.ExitCode -or $result.ExitCode -notin $SuccessCodes) {
        throw "$FilePath $($Arguments -join ' ') failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    return $result
}

# Some installers can wait indefinitely, so process waits are bounded and emit periodic progress.
function Invoke-DevConfigProcess {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [Parameter(Mandatory)] [int] $TimeoutSeconds,
        [switch] $NoNewWindow,
        [string] $RedirectStandardOutput,
        [string] $RedirectStandardError,
        [string] $RedirectStandardInput
    )
    # Start-Process can pick a same-named file from the current folder; Get-Command searches only PATH.
    if (-not [IO.Path]::IsPathRooted($FilePath)) {
        $FilePath = (Get-Command -Name $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    }
    $start = @{ FilePath = $FilePath; PassThru = $true }
    if ($Arguments.Count)         { $start.ArgumentList           = $Arguments }
    if ($NoNewWindow)             { $start.NoNewWindow            = $true }
    if ($RedirectStandardOutput)  { $start.RedirectStandardOutput = $RedirectStandardOutput }
    if ($RedirectStandardError)   { $start.RedirectStandardError  = $RedirectStandardError }
    if ($RedirectStandardInput)   { $start.RedirectStandardInput  = $RedirectStandardInput }

    $process   = Start-Process @start
    # Cache the process handle before exit so Windows PowerShell can still report ExitCode.
    try { $null = $process.Handle } catch { Write-Verbose "Could not hold a handle on $FilePath." }
    $startedAt = Get-Date
    $deadline  = $startedAt.AddSeconds($TimeoutSeconds)
    $nextBeat  = $startedAt.AddSeconds(60)
    while (-not $process.HasExited) {
        $now = Get-Date
        if ($now -ge $deadline) {
            try { $process.Kill() } catch { Write-Verbose "Could not stop $FilePath : $($_.Exception.Message)" }
            $minutes = [Math]::Round($TimeoutSeconds / 60)
            # TimeoutException lets retry logic distinguish a bounded wait from retryable install failures.
            throw [System.TimeoutException]::new("$FilePath did not finish within $minutes minutes, so it was stopped.")
        }
        if ($now -ge $nextBeat) {
            Write-Host "  still working -- $([int]($now - $startedAt).TotalMinutes)m so far" -ForegroundColor DarkGray
            $nextBeat = $now.AddSeconds(60)
        }
        Start-Sleep -Milliseconds 500
    }
    $process.WaitForExit()
    return $process.ExitCode
}

# TLS 1.2 is enabled once so downloads work on Windows PowerShell 5.1 defaults.
function Enable-DevConfigModernTls {
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        Write-Verbose "Could not raise the TLS version: $($_.Exception.Message)"
    }
}

# ReadAllText preserves UTF-8 files without relying on Windows PowerShell 5.1 ANSI decoding.
function Read-DevConfigTextFile {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }
    return [System.IO.File]::ReadAllText($Path)
}

# Write through a UTF-8 no-BOM temp file to avoid truncation and edition-specific encoding behavior.
function Write-DevConfigTextFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $temp = "$Path.new"
    [System.IO.File]::WriteAllText($temp, $Content, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temp -Destination $Path -Force
}
