<#
.SYNOPSIS
  Handles elevation, relaunch arguments, and the single-run guard.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigRunMutex = $null

# The mutex prevents concurrent machine-wide WinGet and registry changes from overlapping.
function Enter-DevConfigSingleInstance {
    $mutex = [System.Threading.Mutex]::new($false, 'Global\WindowsDevConfigSetup')
    try {
        $acquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        # An abandoned mutex grants ownership to this process.
        $acquired = $true
    }

    if (-not $acquired) {
        $mutex.Dispose()
        return $false
    }

    $Script:DevConfigRunMutex = $mutex
    return $true
}

# Release the mutex before the final pause so a completed run does not block the next start.
function Exit-DevConfigSingleInstance {
    if (-not $Script:DevConfigRunMutex) {
        return
    }
    try {
        $Script:DevConfigRunMutex.ReleaseMutex()
    } catch {
        Write-Verbose "The run lock was already released: $($_.Exception.Message)"
    }
    $Script:DevConfigRunMutex.Dispose()
    $Script:DevConfigRunMutex = $null
}

function Test-DevConfigIsAdmin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [System.Security.Principal.WindowsPrincipal]::new($id)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The script the limited task runs. It carries every helper Invoke-DevConfigNativeCommand calls, since the task's
# PowerShell loads none of setup's files.
function Get-DevConfigUnelevatedScript {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [int] $TimeoutSeconds
    )
    $fileLiteral = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($FilePath)
    $outputLiteral = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($OutputPath)
    $argumentLiterals = @($Arguments | ForEach-Object {
        "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($_) + "'"
    })
    $resetHelper = ${function:Reset-DevConfigModulePath}.ToString()
    $nativeHelper = ${function:Invoke-DevConfigNativeCommand}.ToString()
    return @"
function Reset-DevConfigModulePath { $resetHelper }
function Invoke-DevConfigNativeCommand { $nativeHelper }
try {
    `$result = Invoke-DevConfigNativeCommand -FilePath '$fileLiteral' -Arguments @($($argumentLiterals -join ', ')) -TimeoutSeconds $TimeoutSeconds
    [IO.File]::WriteAllText('$outputLiteral', `$result.Output)
    if (`$null -eq `$result.ExitCode) { exit 1 }
    exit `$result.ExitCode
} catch {
    [IO.File]::WriteAllText('$outputLiteral', `$_.Exception.Message)
    if (`$_.Exception -is [TimeoutException]) { exit 258 }
    exit 1
}
"@
}

function Invoke-DevConfigUnelevatedCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    if (-not (Test-DevConfigIsAdmin)) {
        return Invoke-DevConfigNativeCommand -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }

    $taskName = 'WindowsDevConfigUserCommand-' + [guid]::NewGuid().ToString('N')
    $outputPath = [IO.Path]::GetTempFileName()
    $registered = $false
    try {
        $command = Get-DevConfigUnelevatedScript -FilePath $FilePath -Arguments $Arguments -OutputPath $outputPath -TimeoutSeconds $TimeoutSeconds
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $shell = Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $shell -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds ($TimeoutSeconds + 60)) `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        $registered = $true
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextProgress = 60
        $hasStarted = $false
        Start-ScheduledTask -TaskName $taskName
        do {
            Start-Sleep -Milliseconds 500
            $task = Get-ScheduledTask -TaskName $taskName
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            # A new task reports 0x41303 until its first run.
            $hasStarted = $hasStarted -or $task.State -eq 'Running' -or $info.LastTaskResult -ne 0x41303
            if (-not $hasStarted -and $timer.Elapsed.TotalSeconds -ge 30) {
                throw 'Per-user cleanup could not start. Sign in with the account running this script and retry.'
            }
            if ($timer.Elapsed.TotalSeconds -ge ($TimeoutSeconds + 30)) {
                throw "The per-user command timed out: $FilePath $($Arguments -join ' ')."
            }
            if ($timer.Elapsed.TotalSeconds -ge $nextProgress) {
                Write-Host "  still working -- $([int]$timer.Elapsed.TotalMinutes)m so far" -ForegroundColor DarkGray
                $nextProgress += 60
            }
        } while (-not $hasStarted -or $task.State -in @('Running', 'Queued'))

        $exitCode = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$info.LastTaskResult), 0)
        if ($exitCode -eq 258) {
            throw "The per-user command timed out: $FilePath $($Arguments -join ' ')."
        }
        return [pscustomobject]@{ ExitCode = $exitCode; Output = [IO.File]::ReadAllText($outputPath) }
    } finally {
        if ($registered) {
            if ((Get-ScheduledTask -TaskName $taskName).State -in @('Running', 'Queued')) {
                Stop-ScheduledTask -TaskName $taskName
            }
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false | Out-Null
        }
        Remove-Item -LiteralPath $outputPath -Force
    }
}

# Program Files folders from Windows itself, not from environment variables the user can set. A 32-bit process also
# gets the native folder from the 64-bit registry view.
function Get-DevConfigProgramFilesRoots {
    $native = $null
    try {
        $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $native = $key.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion').GetValue('ProgramFilesDir')
    } catch {
        $native = $null
    }
    $roots = [Collections.Generic.List[string]]::new()
    foreach ($root in @($native, [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'))) {
        if ($root -and -not $roots.Contains($root.TrimEnd('\'))) { $roots.Add($root.TrimEnd('\')) }
    }
    return $roots.ToArray()
}
# Admin-owned copies of tools elevated setup needs, found without PATH, which can hold folders the user can write.
# WinGet comes from the App Installer package under Program Files\WindowsApps. $null when missing.
function Get-DevConfigSystemToolPath {
    param(
        [Parameter(Mandatory)] [ValidateSet('winget.exe', 'where.exe')] [string] $Name
    )
    if ($Name -ne 'winget.exe') {
        $path = [IO.Path]::Combine([Environment]::GetFolderPath('System'), $Name)
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        return $null
    }
    $roots = @(Get-DevConfigProgramFilesRoots)
    if (Get-Command 'Get-AppxPackage' -ErrorAction SilentlyContinue) {
        foreach ($package in @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
            Sort-Object { [version]$_.Version } -Descending)) {
            if (-not $package.InstallLocation) { continue }
            $candidate = [IO.Path]::GetFullPath((Join-Path $package.InstallLocation 'winget.exe'))
            foreach ($root in $roots) {
                if ($candidate.StartsWith("$root\WindowsApps\Microsoft.DesktopAppInstaller_", [StringComparison]::OrdinalIgnoreCase) -and
                    (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                    return $candidate
                }
            }
        }
    }
    return $null
}

# Per-user tools (copilot, rustup, npm, VS Code, pymanager, uv) live in folders the user can write, so elevated
# setup runs them as the signed-in user without administrator rights, the way the user would run them. SYSTEM has
# no signed-in user to hand them to, and its own PATH holds no user folders, so it runs them itself.
function Invoke-DevConfigUserTool {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [string[]] $Arguments = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
        return Invoke-DevConfigNativeCommand -FilePath $Name -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }
    return Invoke-DevConfigUnelevatedCommand -FilePath $Name -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
}

# Whether the user's own PATH finds a tool, checked as the user rather than through the elevated PATH.
function Test-DevConfigUserTool {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    $where = Get-DevConfigSystemToolPath -Name 'where.exe'
    try {
        return (Invoke-DevConfigUserTool -Name $where -Arguments @('/q', $Name) -TimeoutSeconds 120).ExitCode -eq 0
    } catch {
        Write-Verbose "Could not look up $Name for the user: $($_.Exception.Message)"
        return $false
    }
}

function Get-DevConfigShellExe {
    $pwsh = Get-DevConfigPwshExe
    if ($pwsh) { $pwsh } else { [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe') }
}

function Get-DevConfigTaskShellExe {
    # Scheduled tasks cannot launch the WindowsApps execution alias that a Store-installed
    # PowerShell 7 leaves on PATH, so resolve to a real file under a machine-wide path.
    foreach ($root in @(Get-DevConfigProgramFilesRoots)) {
        $candidate = Join-Path $root 'PowerShell\7\pwsh.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    # Windows PowerShell always exists at this fixed path, and these steps run on 5.1.
    return [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe')
}

# Quote the script path because Start-Process joins arguments with spaces without adding quotes.
function Get-DevConfigRelaunchArguments {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $Resumed,
        [switch] $AllowUnsigned,
        [switch] $RequestElevation,
        [switch] $ApplyTerminalFont,
        [switch] $NoWait,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart
    )
    $arguments = @('-NoProfile')
    if (-not $AllowUnsigned) {
        $arguments += '-ExecutionPolicy', 'RemoteSigned'
    }
    $arguments += '-File', "`"$ScriptPath`""
    if ($ApplyTerminalFont) {
        $arguments += '-ApplyTerminalFont'
    } else {
        $arguments += '-Action', $Action
        # The default workload is omitted so these command lines match releases that predate workloads.
        if ($Workload -ne 'devconfig') {
            $arguments += '-Workload', $Workload
        }
        # -File passes this as one string; dev-config.ps1 splits it at the commas.
        $skipIds = @($Skip | Where-Object { $_ })
        if ($skipIds.Count -gt 0) {
            $arguments += '-Skip', ($skipIds -join ',')
        }
        if (-not $RequestElevation) {
            $arguments += '-NoElevate'
        }
        if ($Resumed) {
            $arguments += '-Resumed'
        }
        if ($RestartWhenNeeded) {
            $arguments += '-RestartWhenNeeded'
        }
        if ($NoRestart) {
            $arguments += '-NoRestart'
        }
        if ($NoWait) {
            $arguments += '-NoWait'
        }
    }
    if ($AllowUnsigned) {
        $arguments += '-AllowUnsigned'
    }
    return $arguments
}

function Invoke-DevConfigElevate {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $NoElevate,
        [switch] $Resumed,
        [switch] $AllowUnsigned,
        [switch] $NoWait,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart
    )

    if (Test-DevConfigIsAdmin) {
        return
    }

    if ($NoElevate) {
        throw 'Not running as Administrator and -NoElevate was passed; re-launch from an elevated shell.'
    }

    Write-Host 'This needs to run elevated once (a UAC prompt will appear)...' -ForegroundColor Yellow

    $shell = if ($Action -eq 'Uninstall') {
        Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    } else {
        Get-DevConfigShellExe
    }
    # Preserve -Resumed so the elevated process continues after the WSL reboot.
    $relaunchArgs = Get-DevConfigRelaunchArguments -ScriptPath $ScriptPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -NoWait:$NoWait -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart
    try {
        $proc = Start-Process -FilePath $shell -ArgumentList $relaunchArgs -Verb RunAs -Wait -PassThru
    } catch {
        # A declined UAC prompt returns here; pause so Explorer-launched users can read the reason.
        Write-Host ''
        Write-Host 'Setup needs Administrator rights to continue, so nothing was changed.' -ForegroundColor Yellow
        Write-Host 'Run it again and accept the prompt, or start it from an elevated terminal.' -ForegroundColor Yellow
        Wait-DevConfigKeyPress
        exit 1
    }

    # The elevated relaunch did the work, so this process reports its exit code.
    exit $proc.ExitCode
}
