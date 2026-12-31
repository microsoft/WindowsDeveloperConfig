<#
.SYNOPSIS
  The machine and user phases of a setup run.

.DESCRIPTION
  Full and Partial runs are split in two. The machine phase runs elevated, from the install folder only
  administrators can change, with a PATH trimmed to folders only administrators can change. It runs the steps that
  need administrator rights and leaves a hand-off record in the install folder. The user phase then runs as the
  signed-in user, without administrator rights, from the same verified files. It runs the steps that change only that
  user, keeps its own log and state in the user's folder, and ends the run.

  Data only flows from the machine phase to the user phase: nothing elevated reads a file the user phase writes.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# The user phase's log, tally and progress live here; the install folder is only administrators'.
function Get-DevConfigUserStateDirectory {
    # An elevated process writing in the user's own folder could be pointed elsewhere through a link the user plants.
    if ((Test-DevConfigIsAdmin) -and (Test-DevConfigRunsForSignedInUser)) {
        throw "The user phase's folder is written only without administrator rights."
    }
    $root = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $root) {
        throw 'This account has no local app data folder for the user phase to keep its log in.'
    }
    $directory = [IO.Path]::Combine($root, 'CalmOS')
    [void][IO.Directory]::CreateDirectory($directory)
    return $directory
}

# The user phase configures the account it runs as, so it refuses SYSTEM, and refuses administrator rights when the
# same account also runs without them: those tools would then run elevated from folders the user can change.
function Assert-DevConfigUserPhaseAccount {
    if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
        throw 'The user phase configures a signed-in user. Run it as that user, not as SYSTEM.'
    }
    if ((Test-DevConfigIsAdmin) -and (Test-DevConfigRunsForSignedInUser)) {
        throw 'The user phase runs without administrator rights. Run it from a PowerShell window that is not elevated.'
    }
}

# One record per run, so a second run's machine phase can't replace the record the first run's user phase reads.
function Get-DevConfigHandoffPath {
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{32}$')] [string] $RunId
    )
    return (Join-Path $Directory "$Script:DevConfigWorkload-handoff-$RunId.json")
}

# Whether another run's user phase holds this user's lock, for instance while it asks about or counts down to a restart.
# A new run then waits for it rather than start a machine phase that would cancel that run's resume task.
function Test-DevConfigUserPhaseRunning {
    try {
        $mutex = [System.Threading.Mutex]::new($false, 'Local\WindowsDevConfigSetup-User')
    } catch [System.UnauthorizedAccessException] {
        return $true
    }
    try {
        try {
            $acquired = $mutex.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if ($acquired) {
            $mutex.ReleaseMutex()
        }
        return -not $acquired
    } finally {
        $mutex.Dispose()
    }
}

# Written by the machine phase in the install folder at the end of every run, failed ones included.
function Save-DevConfigHandoff {
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [int] $ExitCode,
        [string] $Message,
        [bool] $RestartRequired,
        [bool] $RestartRecorded
    )
    $state = [ordered]@{
        v                     = 1
        runId                 = $Script:DevConfigRunId
        workload              = $Script:DevConfigWorkload
        action                = $Script:DevConfigAction
        exitCode              = $ExitCode
        message               = if ($Message) { $Message } else { $null }
        changed               = [int]$Script:DevConfigTally.Done
        alreadyOk             = [int]$Script:DevConfigTally.AlreadyOk
        flaggedSteps          = @($Script:DevConfigWarnedSteps)
        restartPendingSteps   = @($Script:DevConfigRestartPendingSteps)
        notes                 = @($Script:DevConfigNotes | ForEach-Object { [ordered]@{ message = $_.Message; warning = [bool]$_.Warning } })
        restartRequired       = $RestartRequired
        restartRecorded       = $RestartRecorded
        afterRestart          = [bool]$Script:DevConfigAfterRestart
        restartRequestPending = [bool]$Script:DevConfigRestartRequestPending
        logPath               = Get-DevConfigLogPath
    }
    Write-DevConfigTextFile -Path (Get-DevConfigHandoffPath -Directory $Directory -RunId $Script:DevConfigRunId) -Content ($state | ConvertTo-Json -Depth 5)
    # Earlier runs' records are no longer read once a day has passed.
    $cutoff = [DateTime]::UtcNow.AddDays(-1)
    foreach ($old in @(Get-ChildItem -LiteralPath $Directory -Filter "$Script:DevConfigWorkload-handoff-*.json" -File -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTimeUtc -lt $cutoff) {
            Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

# The machine phase's record for this run, or $null when there is none. Types are checked before anything is used.
function Read-DevConfigHandoff {
    param(
        [Parameter(Mandatory)] [string] $Directory,
        [Parameter(Mandatory)] [string] $RunId
    )
    $path = Get-DevConfigHandoffPath -Directory $Directory -RunId $RunId
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    $saved = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    if ($saved -isnot [Management.Automation.PSCustomObject]) {
        throw "The machine phase's record isn't a JSON object: $path"
    }
    $properties = @($saved.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($name in 'v', 'runId', 'workload', 'exitCode', 'changed', 'alreadyOk', 'flaggedSteps', 'restartPendingSteps',
        'notes', 'restartRequired', 'restartRecorded', 'afterRestart', 'restartRequestPending') {
        if ($properties -notcontains $name) {
            throw "The machine phase's record has no $name`: $path"
        }
    }
    if ($saved.runId -isnot [string] -or $saved.runId -ne $RunId -or $saved.workload -ne $Script:DevConfigWorkload) {
        return $null
    }
    foreach ($name in 'restartRequired', 'restartRecorded', 'afterRestart', 'restartRequestPending') {
        if ($saved.$name -isnot [bool]) {
            throw "The machine phase's record has an invalid $name`: $path"
        }
    }
    $notes = @(foreach ($note in @($saved.notes)) {
        if ($note -isnot [Management.Automation.PSCustomObject] -or $note.message -isnot [string]) {
            throw "The machine phase's record has an invalid note: $path"
        }
        [pscustomobject]@{ Message = $note.message; Warning = [bool]$note.warning }
    })
    return [pscustomobject]@{
        ExitCode              = [int]$saved.exitCode
        Message               = if ($properties -contains 'message' -and $saved.message -is [string]) { $saved.message } else { $null }
        Changed               = [int]$saved.changed
        AlreadyOk             = [int]$saved.alreadyOk
        FlaggedSteps          = @($saved.flaggedSteps | ForEach-Object { [string]$_ } | Where-Object { $_ })
        RestartPendingSteps   = @($saved.restartPendingSteps | ForEach-Object { [string]$_ } | Where-Object { $_ })
        Notes                 = $notes
        RestartRequired       = $saved.restartRequired
        RestartRecorded       = $saved.restartRecorded
        AfterRestart          = $saved.afterRestart
        RestartRequestPending = $saved.restartRequestPending
        LogPath               = if ($properties -contains 'logPath' -and $saved.logPath -is [string]) { $saved.logPath } else { $null }
    }
}

# Copies the machine phase's progress events for this run into the user's progress file as the elevated process writes
# them, until it exits. Its run.end is held back and returned, since the user phase ends the run. -Skip leaves out
# events an earlier run already copied (after a restart), and without -To this only counts this run's events.
# Keep identical to bootstrap.ps1.
function Copy-DevConfigMachineProgress {
    param(
        [Diagnostics.Process] $Process,
        [Parameter(Mandatory)] [string] $From,
        [string] $To,
        [Parameter(Mandatory)] [string] $RunId,
        [int] $Skip = 0,
        [switch] $Append
    )
    $encoding = [Text.UTF8Encoding]::new($false)
    $copied = 0
    $runEnd = $null
    $out = $null
    # Complete lines already read, by character count, the file's first line when they were read, and how many of them
    # were this run's. A different first line means the machine phase started the file over.
    $read = 0
    $firstLine = $null
    $index = 0
    # Progress never stops a run: when the file stays locked, the events are dropped and the wait goes on.
    if ($To) {
        $mode = if ($Append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
        for ($attempt = 1; $attempt -le 5 -and -not $out; $attempt++) {
            try {
                $out = [IO.FileStream]::new($To, $mode, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete')
            } catch {
                Write-Verbose "Could not open the progress file: $($_.Exception.Message)"
                Start-Sleep -Milliseconds (50 * $attempt)
            }
        }
    }
    try {
        do {
            $exited = (-not $Process) -or $Process.HasExited
            $text = ''
            try {
                $in = [IO.FileStream]::new($From, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
                try {
                    $reader = [IO.StreamReader]::new($in, $encoding)
                    $text = $reader.ReadToEnd()
                } finally {
                    $in.Dispose()
                }
            } catch [IO.FileNotFoundException] {
                $text = ''
            } catch [IO.DirectoryNotFoundException] {
                $text = ''
            } catch [IO.IOException] {
                $text = ''
            }
            $newline = $text.IndexOf([char]10)
            $currentFirst = if ($newline -ge 0) { $text.Substring(0, $newline) } else { $null }
            if ($currentFirst -ne $firstLine -or $text.Length -lt $read) {
                $firstLine = $currentFirst
                $read = 0
                $index = 0
            }
            # Only complete lines count; the last one is still being written until its newline arrives.
            $last = $text.LastIndexOf([char]10)
            $lines = @()
            if ($last -ge $read) {
                $lines = @($text.Substring($read, $last + 1 - $read).Split([char]10))
                $read = $last + 1
            }
            foreach ($line in $lines) {
                if (-not $line) { continue }
                try { $record = $line | ConvertFrom-Json } catch { continue }
                if ($record -isnot [Management.Automation.PSCustomObject] -or -not $record.PSObject.Properties['runId'] -or
                    $record.runId -ne $RunId -or -not $record.PSObject.Properties['event']) {
                    continue
                }
                $index++
                if ($index -le $Skip + $copied) { continue }
                $copied++
                if ($record.event -eq 'run.end') {
                    $runEnd = $line
                    continue
                }
                if ($out) {
                    try {
                        $data = $encoding.GetBytes($line + "`n")
                        $out.Write($data, 0, $data.Length)
                        $out.Flush()
                    } catch {
                        Write-Verbose "Could not copy a progress event: $($_.Exception.Message)"
                    }
                }
            }
            if (-not $exited) { Start-Sleep -Milliseconds 250 }
        } while (-not $exited)
    } finally {
        if ($out) { $out.Dispose() }
    }
    return [pscustomobject]@{ Count = $Skip + $copied; RunEnd = $runEnd }
}

# Starts the machine phase elevated (one UAC prompt), copies its progress while it runs and returns its exit code, or
# $null when the prompt was declined.
function Invoke-DevConfigMachinePhase {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [string] $ProgressFrom,
        [string] $ProgressTo,
        [Parameter(Mandatory)] [string] $RunId,
        [switch] $AppendProgress
    )
    $skip = 0
    # After a restart the relay skips the events it already copied, unless the machine phase will start its own file
    # over because that holds another run; then every event in it is new.
    if ($ProgressTo -and $AppendProgress -and (Get-DevConfigProgressRunState -Path $ProgressFrom -RunId $RunId) -ne 'Other') {
        $skip = (Copy-DevConfigMachineProgress -From $ProgressFrom -RunId $RunId).Count
    }
    try {
        $proc = Start-Process -FilePath (Get-DevConfigShellExe) -ArgumentList $Arguments -Verb RunAs -PassThru
    } catch {
        return $null
    }
    # Holding the handle keeps the exit code readable in Windows PowerShell.
    $null = $proc.Handle
    $runEnd = $null
    if ($ProgressTo) {
        $runEnd = (Copy-DevConfigMachineProgress -Process $proc -From $ProgressFrom -To $ProgressTo -RunId $RunId -Skip $skip -Append:$AppendProgress).RunEnd
    }
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; RunEnd = $runEnd }
}

# Started from an elevated window, setup has no unelevated process to hand the user phase back to, so one task runs it
# as the signed-in user, with that user's own limited rights, in a window of its own. Only the task's exit code comes back.
function Invoke-DevConfigUserPhaseTask {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments
    )
    if ((Get-DevConfigSessionId) -eq 0) {
        throw 'The user phase runs as the signed-in user, and this session has no desktop to run it in. Run setup again from a desktop sign-in.'
    }
    $taskName = 'WindowsDevConfigUserPhase-' + [guid]::NewGuid().ToString('N')
    $registered = $false
    try {
        $action = New-ScheduledTaskAction -Execute (Get-DevConfigTaskShellExe) -Argument ($Arguments -join ' ')
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 12) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        $registered = $true
        Write-Host ''
        Write-Host 'The rest of setup runs as you, without administrator rights, in its own window...' -ForegroundColor DarkCyan
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $hasStarted = $false
        Start-ScheduledTask -TaskName $taskName
        do {
            Start-Sleep -Milliseconds 500
            $task = Get-ScheduledTask -TaskName $taskName
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            # A new task reports 0x41303 until its first run.
            $hasStarted = $hasStarted -or $task.State -eq 'Running' -or $info.LastTaskResult -ne 0x41303
            if (-not $hasStarted -and $timer.Elapsed.TotalSeconds -ge 30) {
                throw 'The user phase could not start. Run setup again from a PowerShell window that is not elevated.'
            }
        } while (-not $hasStarted -or $task.State -in @('Running', 'Queued'))
        return [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$info.LastTaskResult), 0)
    } finally {
        if ($registered) {
            if ((Get-ScheduledTask -TaskName $taskName).State -in @('Running', 'Queued')) {
                Stop-ScheduledTask -TaskName $taskName
            }
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false | Out-Null
        }
    }
}
