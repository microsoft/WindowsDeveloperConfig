<#
.SYNOPSIS
  Configures or cleans up a Windows developer workstation, or applies one developer workload.

.DESCRIPTION
  -Workload picks a workload from definitions.json. The default, devconfig, is the complete
  Windows Dev Config setup; other workloads, such as winui, reuse the same phases, helpers,
  elevation, logging, and summary.

  Setup (Full and Partial) runs in two phases. The machine phase runs elevated and makes the changes
  that need administrator rights: packages, machine settings, fonts, WSL. The user phase then runs as
  the signed-in user, without administrator rights, and makes that user's changes: their settings,
  Terminal, profile, and per-user tools. Started from a normal window, this script asks for
  administrator rights once for the machine phase and runs the user phase itself. Started from an
  elevated window, it runs the user phase as the signed-in user in a window of its own. -Scope Machine
  or -Scope User runs one phase alone. Cleanup (Uninstall) still runs as one elevated run.

  -Skip leaves out settings, steps, and packages by id, such as registry-system/Sudo,
  fonts/CascadiaDefaultFont, or Microsoft.AzureCLI. Skipped items are never checked or changed.
  Ids can be passed as an array or as one comma-separated string. An unknown id stops the run
  before anything changes.

  Setup finishes everything that doesn't need a restart first. When something, such as WSL, still
  needs one, it asks "Restart now? [Y/n]" if someone is at the console; otherwise it exits with 3010.
  Either way, after the restart run the same command again; it picks up where it left off.
  -NoRestart never restarts or asks, for callers that handle the restart themselves.
  -RestartWhenNeeded restarts by itself and registers a task that resumes setup after the restart.
#>

[CmdletBinding()]
param(
    [switch] $NoElevate,
    [switch] $Resumed,
    [switch] $AllowUnsigned,
    [switch] $ApplyTerminalFont,
    # Writes <workload>-progress.jsonl (JSON Lines); see catalog/README.md.
    [switch] $Progress,
    # Never wait for a key before closing, for a caller that shows the result itself.
    [switch] $NoWait,
    [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
    [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
    [string[]] $Skip,
    [switch] $RestartWhenNeeded,
    [switch] $NoRestart,
    # All runs both phases. Machine or User runs one phase alone.
    [ValidateSet('All', 'Machine', 'User')] [string] $Scope = 'All',
    # Set by setup itself when it starts a phase of a run it drives.
    [ValidatePattern('^[0-9a-f]{32}$')] [string] $RunId,
    [switch] $RelayMachineProgress
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Elevated setup loads modules only from admin-owned folders: never the user's Documents or an inherited path,
# which a standard user could fill. Listing this edition's folders first also keeps the other edition's out.
# .NET calls only: no cmdlet runs (or is looked up on PATH or the old module path) before the reset, and the folders
# come from Windows, not from environment variables the user can set.
$env:PSModulePath = [string]::Join(';', [string[]]@(
    [IO.Path]::Combine($PSHOME, 'Modules')
    if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
    [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
    [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
))

$stepsDir = Join-Path $PSScriptRoot 'steps'
$securityCode = [IO.File]::ReadAllText((Join-Path $stepsDir '_security.ps1'))
if (-not $AllowUnsigned) {
    # Verify and execute the same text to avoid a file-swap race.
    $signature = Get-AuthenticodeSignature -Content ([Text.Encoding]::Unicode.GetBytes($securityCode)) -SourcePathOrExtension '.ps1'
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
        $signature.SignerCertificate.Subject -ne 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US') {
        throw 'The setup security helper failed Microsoft signature verification. Run bootstrap.ps1 to reinstall; use -AllowUnsigned only for development.'
    }
}
. ([scriptblock]::Create($securityCode))
if (-not $AllowUnsigned) {
    Assert-DevConfigProtectedTree -Directory $PSScriptRoot
    Assert-DevConfigMicrosoftSigned -Directory $PSScriptRoot
}

# Windows PowerShell 5.1 defaults to ANSI; force UTF-8 for console symbols.
try {
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding           = $utf8NoBom
} catch {
    Write-Verbose "Could not force UTF-8 console encoding: $($_.Exception.Message)"
}

. (Join-Path $stepsDir '_console.ps1')
$Script:DevConfigNoWait = [bool]$NoWait
. (Join-Path $stepsDir '_step-runner.ps1')
. (Join-Path $stepsDir '_elevation.ps1')
. (Join-Path $stepsDir '_reboot-resume.ps1')
. (Join-Path $stepsDir '_registry.ps1')
. (Join-Path $stepsDir '_environment.ps1')
. (Join-Path $stepsDir '_retry.ps1')
. (Join-Path $stepsDir '_terminal.ps1')
. (Join-Path $stepsDir '_winget.ps1')
. (Join-Path $stepsDir '_pwsh-bootstrap.ps1')
. (Join-Path $stepsDir '_definitions.ps1')
. (Join-Path $stepsDir '_workload.ps1')
. (Join-Path $stepsDir '_phases.ps1')

$Script:DevConfigAllowUnsigned = [bool]$AllowUnsigned
$Script:DevConfigMachinePathOnly = $true
# Checked before anything else runs, -ApplyTerminalFont included.
if ($NoRestart -and $RestartWhenNeeded) {
    Write-Host '-NoRestart and -RestartWhenNeeded contradict each other; pass one or neither.' -ForegroundColor Red
    Wait-DevConfigKeyPress
    exit 1
}
$Script:DevConfigProgress = [bool]$Progress -and -not $ApplyTerminalFont
if ($ApplyTerminalFont) {
    . (Join-Path $stepsDir 'fonts.ps1')
    $pendingPath = Get-DevConfigPendingTerminalFontPath
    if (-not (Test-Path -LiteralPath $pendingPath)) {
        Write-Host 'No Terminal font update is pending.'
        exit 0
    }
    $logPath = [IO.Path]::ChangeExtension($pendingPath, '.log')
    Start-DevConfigLog -Path $logPath
    $failure = $null
    try {
        Invoke-DevConfigPendingTerminalFont
    } catch {
        $failure = $_
        Write-Host "The Terminal font update failed: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Full log: $logPath" -ForegroundColor DarkGray
    } finally {
        Stop-DevConfigLog
    }
    if ($failure) {
        Wait-DevConfigKeyPress -TimeoutSeconds 60
        exit 1
    }
    exit 0
}

# The workload decides which phases run; everything else in this script is shared by every workload.
$Workload = $Workload.ToLowerInvariant()
$Script:DevConfigWorkload = $Workload
try {
    if ($Action -eq 'Uninstall' -and $Scope -ne 'All') {
        throw 'Cleanup (-Action Uninstall) runs as one elevated run, so it takes no -Scope.'
    }
    if (($RunId -or $RelayMachineProgress) -and $Scope -eq 'All') {
        throw '-RunId and -RelayMachineProgress belong to the phases setup starts itself, with -Scope Machine or User.'
    }
    if ($RelayMachineProgress -and $Scope -ne 'User') {
        throw '-RelayMachineProgress applies to the user phase only.'
    }
    $Skip = @(ConvertTo-DevConfigSkipIds -Skip $Skip)
    $definition = Get-DevConfigWorkload -Workload $Workload -Action $Action
    if ($Skip.Count -gt 0) {
        Assert-DevConfigWorkloadSkipIds -Skip $Skip -Workload $Workload `
            -Actions @($definition['Actions']) -OrchestratorPath $PSCommandPath
    }
    if ($Scope -eq 'User') {
        Assert-DevConfigUserPhaseAccount
    }
} catch {
    # Pause so the reason stays readable when this runs in a window that closes on exit.
    Write-Host $_.Exception.Message -ForegroundColor Red
    Wait-DevConfigKeyPress
    exit 1
}
$Script:DevConfigSkip = $Skip
$workloadName = $definition['Name']

# A resume task runs at every sign-in, unattended. It continues only when the saved request shows Windows restarted
# since; otherwise it exits at once, without UAC or a pause, and a manual run picks up instead.
# A phase the driver started was already checked by it.
if ($Resumed -and $Action -ne 'Uninstall' -and -not $RunId) {
    $resumeRequest = Get-DevConfigRestartRequest -Directory $PSScriptRoot
    if ($resumeRequest.State -eq 'Pending') {
        Write-Host "Windows hasn't restarted yet, so $workloadName setup continues after the restart." -ForegroundColor Yellow
        exit $Script:DevConfigRestartExitCode
    }
    if ($resumeRequest.State -ne 'Restarted') {
        $why = if ($resumeRequest.Reason) { $resumeRequest.Reason } else { 'no restart request was saved' }
        Write-Host "Setup could not confirm that Windows restarted, so it didn't continue on its own: $why." -ForegroundColor Yellow
        Write-Host 'Run the same command again to finish; it picks up where it left off.' -ForegroundColor Yellow
        exit 1
    }
}

# TLS is configured before any download step runs.
Enable-DevConfigModernTls

# Which phase this process runs. 'All' runs every step here: cleanup, and accounts with no lower-rights user to
# protect (SYSTEM, UAC off, the built-in Administrator), as setup always did.
$Script:DevConfigScope = 'All'
# Set when this elevated process also has the signed-in user's phase to start, in a task.
$startsUserPhaseTask = $false
if ($Action -ne 'Uninstall' -and $Scope -eq 'All' -and (Test-DevConfigUserPhaseRunning)) {
    Write-Host ''
    Write-Host 'Setup is already running in another window.' -ForegroundColor Yellow
    Write-Host 'Switch to it rather than starting a second copy -- they would fight over the same installs.' -ForegroundColor DarkGray
    Wait-DevConfigKeyPress
    exit 1
}
if ($Action -ne 'Uninstall') {
    if ($Scope -ne 'All') {
        $Script:DevConfigScope = $Scope
    } elseif (-not (Test-DevConfigIsAdmin)) {
        # Not elevated: this process drives the run. It starts the machine phase elevated, then runs the user phase
        # itself, from the same verified files.
        if ($NoElevate) {
            Write-Host 'Not running as Administrator and -NoElevate was passed; re-launch from an elevated shell.' -ForegroundColor Red
            Wait-DevConfigKeyPress
            exit 1
        }
        $userStateDir = Get-DevConfigUserStateDirectory
        # After a restart the run keeps the id the user phase saved, so its progress continues in the same file.
        $savedRunId = $null
        if ($Resumed) {
            $savedRunId = Get-DevConfigSavedRunId -Path (Get-DevConfigTallyPath -Directory $userStateDir)
        }
        $driverRunId = if ($savedRunId) { $savedRunId } else { [guid]::NewGuid().ToString('N') }
        $progressFrom = $null
        $progressTo = $null
        if ($Script:DevConfigProgress) {
            $progressFrom = Join-Path $PSScriptRoot "$Workload-progress.jsonl"
            $progressTo = Join-Path $userStateDir "$Workload-progress.jsonl"
        }
        Write-Host 'Setup needs Administrator rights for the machine phase (a UAC prompt will appear)...' -ForegroundColor Yellow
        # The machine phase never asks about a restart or waits for a key; this process does both at the end.
        $machineArguments = Get-DevConfigRelaunchArguments -ScriptPath $PSCommandPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned `
            -Progress:$Script:DevConfigProgress -NoWait -RequestElevation -Action $Action -Workload $Workload -Skip $Skip `
            -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart -Scope Machine -RunId $driverRunId
        # The user's progress file gets this run's events only when it holds this run or another (then it starts over).
        # One that stays locked or can't be read gets none: appending could mix two runs, and starting over could erase
        # this run's own events.
        $progressState = if ($progressTo) { Get-DevConfigProgressRunState -Path $progressTo -RunId $driverRunId } else { $null }
        if ($progressState -eq 'Unknown') {
            $progressTo = $null
        }
        # After a restart the machine phase's events go after the ones already there.
        $appendProgress = [bool]$savedRunId -and $progressState -eq 'Mine'
        $machine = Invoke-DevConfigMachinePhase -Arguments $machineArguments -ProgressFrom $progressFrom -ProgressTo $progressTo `
            -RunId $driverRunId -AppendProgress:$appendProgress
        if (-not $machine) {
            # A declined UAC prompt returns here; pause so Explorer-launched users can read the reason.
            Write-Host ''
            Write-Host 'Setup needs Administrator rights to continue, so nothing was changed.' -ForegroundColor Yellow
            Write-Host 'Run it again and accept the prompt, or start it from an elevated terminal.' -ForegroundColor Yellow
            Wait-DevConfigKeyPress
            exit 1
        }
        if ($machine.ExitCode -ne 0 -and $machine.ExitCode -ne $Script:DevConfigRestartExitCode) {
            # The user phase doesn't start after a failed machine phase, so the machine phase's run.end ends the run. It
            # goes only into this run's file; when the relay couldn't open it, it still holds an earlier run.
            if ($progressTo -and $machine.RunEnd -and (Get-DevConfigProgressRunState -Path $progressTo -RunId $driverRunId) -eq 'Mine') {
                $null = Write-DevConfigProgressBytes -Path $progressTo -Mode Append -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($machine.RunEnd + "`n"))
            }
            $handoff = $null
            try {
                $handoff = Read-DevConfigHandoff -Directory $PSScriptRoot -RunId $driverRunId
            } catch {
                Write-Verbose "Could not read the machine phase's record: $($_.Exception.Message)"
            }
            Write-Host ''
            Write-Host "$workloadName setup stopped in the machine phase (exit code $($machine.ExitCode))." -ForegroundColor Red
            if ($handoff -and $handoff.Message) {
                Write-Host "  $($handoff.Message)" -ForegroundColor Red
            }
            $machineLog = if ($handoff -and $handoff.LogPath) { $handoff.LogPath } else { Join-Path $PSScriptRoot "$Workload-log.txt" }
            Write-Host "  Full log: $machineLog" -ForegroundColor DarkGray
            Write-Host '  Nothing already applied was undone -- running this again picks up where it left off.' -ForegroundColor DarkGray
            Wait-DevConfigKeyPress
            exit 1
        }
        $Scope = 'User'
        $Script:DevConfigScope = 'User'
        $RunId = $driverRunId
    } elseif (Test-DevConfigRunsForSignedInUser) {
        # Elevated by an account that also runs without administrator rights: the machine phase runs here, and the
        # user phase as the signed-in user in a task. -Scope stays All so a PowerShell 7 relaunch decides the same.
        $Script:DevConfigScope = 'Machine'
        $startsUserPhaseTask = $true
    }
}

# A machine phase started on its own elevates itself; the driver above already started it elevated.
if ($Script:DevConfigScope -ne 'User') {
    $elevateScope = if ($Scope -eq 'Machine') { 'Machine' } else { 'All' }
    Invoke-DevConfigElevate -ScriptPath $PSCommandPath -NoElevate:$NoElevate -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -Progress:$Script:DevConfigProgress -NoWait:$NoWait -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart -Scope $elevateScope -RunId $RunId
}

# An elevated process inherits the user's PATH; drop it before any tool runs.
Update-DevConfigSessionPath

# Under admin approval the inherited TEMP is the signed-in user's own folder, which that user can change under an
# elevated process: downloads, extracted archives, compiled helpers. The elevated run uses a folder only administrators
# can change instead, and its installers inherit it. A relaunch makes its own and this one is removed when it ends.
$adminTemp = $null
if ((Test-DevConfigIsAdmin) -and (Test-DevConfigRunsForSignedInUser)) {
    $adminTemp = New-DevConfigAdminOnlyFolder -Prefix 'CalmOS-temp-'
    $env:TEMP = $adminTemp
    $env:TMP = $adminTemp
}
$relaunchReturned = $false
try {
    if ($Action -eq 'Uninstall') {
        Invoke-DevConfigEnsureCleanupShell -ScriptPath $PSCommandPath -AllowUnsigned:$AllowUnsigned -Progress:$Script:DevConfigProgress -NoWait:$NoWait -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart
    } else {
        # WinGet module behavior is more consistent in PowerShell 7 than in Windows PowerShell 5.1.
        Invoke-DevConfigEnsurePwsh -ScriptPath $PSCommandPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -Progress:$Script:DevConfigProgress -NoWait:$NoWait -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart -Scope $Scope -RunId $RunId -RelayMachineProgress:$RelayMachineProgress
    }
    $relaunchReturned = $true
} finally {
    # A relaunch exits this process from inside the call; only then is the folder done with here.
    if (-not $relaunchReturned -and $adminTemp) {
        Remove-Item -LiteralPath $adminTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# The machine phase of a run this setup drives: another process ends the run, asks about the restart and waits.
$machineDriven = $Script:DevConfigScope -eq 'Machine' -and ($RunId -or $startsUserPhaseTask)
# The user phase of such a run: it ends the run for both phases.
$userDriven = $Script:DevConfigScope -eq 'User' -and [bool]$RunId

# The lock starts after relaunches so the worker process owns the log file.
# Workloads share one lock because they install through the same WinGet and registry paths.
if (-not (Enter-DevConfigSingleInstance)) {
    Write-Host ''
    Write-Host 'Setup is already running in another window.' -ForegroundColor Yellow
    Write-Host 'Switch to it rather than starting a second copy -- they would fight over the same installs.' -ForegroundColor DarkGray
    if (-not $machineDriven) {
        Wait-DevConfigKeyPress
    }
    exit 1
}

# A machine phase whose UAC prompt waited while another run's user phase started must not cancel that run's resume task.
if ($Script:DevConfigScope -eq 'Machine' -and (Test-DevConfigUserPhaseRunning)) {
    Write-Host ''
    Write-Host 'Setup is already running in another window.' -ForegroundColor Yellow
    if ($adminTemp) { Remove-Item -LiteralPath $adminTemp -Recurse -Force -ErrorAction SilentlyContinue }
    exit 1
}

# The install folder holds the machine phase's state; the user phase keeps its own in the user's folder.
$Script:DevConfigStateDir = if ($Script:DevConfigScope -eq 'User') { Get-DevConfigUserStateDirectory } else { $PSScriptRoot }
Start-DevConfigLog -Path (Join-Path $Script:DevConfigStateDir "$Workload-log.txt") -Append:$Resumed

# Any prior resume task for this workload is stale once this run starts.
Clear-DevConfigResume

$Script:DevConfigResumed = [bool]$Resumed -and $Action -ne 'Uninstall'
$Script:DevConfigAction = $Action
$Script:DevConfigRunId = $null
if ($Script:DevConfigResumed) {
    # Restore the pre-reboot tally so the final summary covers the whole run.
    Restore-DevConfigTally -Path (Get-DevConfigTallyPath -Directory $Script:DevConfigStateDir)
}
$restoredRunId = $Script:DevConfigRunId
# A driven phase takes the run's id from the process that drives it.
if ($RunId) {
    $Script:DevConfigRunId = $RunId
} elseif (-not $Script:DevConfigRunId) {
    $Script:DevConfigRunId = [guid]::NewGuid().ToString('N')
}
# Running the same command again is the resume; the saved request tells it whether Windows restarted in between.
# Only that saved evidence counts: -Resumed alone doesn't prove a restart happened. The machine phase owns the request;
# the user phase only reads it.
$restartRequest = [pscustomobject]@{ State = 'None'; Waiting = @(); Reason = $null; Path = $null }
if ($Action -ne 'Uninstall') {
    $restartRequest = Get-DevConfigRestartRequest -Directory $PSScriptRoot
}
$Script:DevConfigAfterRestart = $restartRequest.State -eq 'Restarted'
$Script:DevConfigRestartRequestPending = $restartRequest.State -eq 'Pending'

$failure = $null
# The machine phase's record of this run. The user phase reads it to finish the run: the restart it needs, and its
# counts, flags and notes for the summary.
$handoff = $null
if ($userDriven) {
    try {
        $handoff = Read-DevConfigHandoff -Directory $PSScriptRoot -RunId $RunId
        if (-not $handoff) {
            throw "The machine phase left no record of this run in $PSScriptRoot, so the user phase can't finish it. Run setup again."
        }
        # Read before the run, so steps such as Ubuntu see the restart the machine phase is waiting for.
        $Script:DevConfigAfterRestart = $handoff.AfterRestart
        $Script:DevConfigRestartRequestPending = $handoff.RestartRequestPending
        if ($handoff.RestartRequired) {
            $Script:DevConfigRestartRequired = $true
        }
    } catch {
        $failure = $_
    }
}

# Load phase files and check function and parameter names before running any phase. A split run then keeps the
# phases with steps for this process; the numbers count both phases' together, machine first.
$phases = @($definition['Phases'])
$phaseOffset = 0
$phaseTotal = $phases.Count
if (-not $failure) {
    try {
        foreach ($phase in $phases) {
            $path = Join-Path $stepsDir $phase.File
            if (-not (Test-Path -LiteralPath $path)) {
                $rerun = "bootstrap.ps1 -Action $Action"
                if ($Workload -ne 'devconfig') { $rerun += " -Workload $Workload" }
                if ($Skip.Count -gt 0) { $rerun += " -Skip $($Skip -join ',')" }
                if ($RestartWhenNeeded) { $rerun += ' -RestartWhenNeeded' }
                if ($NoRestart) { $rerun += ' -NoRestart' }
                $operationName = if ($Action -eq 'Uninstall') { 'cleanup' } else { 'setup' }
                throw "The $operationName script is missing: $path. Run $rerun to reinstall it."
            }
            . $path
            $null = Resolve-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath $PSCommandPath
        }
        if ($Script:DevConfigScope -ne 'All') {
            $phaseScopes = @(Get-DevConfigWorkloadPhaseScopes -Phases $phases -OrchestratorPath $PSCommandPath)
            $machinePhases = @($phaseScopes | Where-Object { $_.Scopes -contains 'Machine' } | ForEach-Object { $_.Phase })
            $userPhases = @($phaseScopes | Where-Object { $_.Scopes -contains 'User' } | ForEach-Object { $_.Phase })
            # @() keeps one phase or none an array.
            $phases = @(if ($Script:DevConfigScope -eq 'Machine') { $machinePhases } else { $userPhases })
            if ($machineDriven -or $userDriven) {
                $phaseTotal = $machinePhases.Count + $userPhases.Count
                if ($userDriven) { $phaseOffset = $machinePhases.Count }
            } else {
                $phaseTotal = $phases.Count
            }
        }
    } catch {
        $failure = $_
    }
}

# Setup's progress file is the user's: the user phase writes it, with the machine phase's events copied in. The machine
# phase writes its own in the install folder, and cleanup, still one elevated run, writes there too.
$progressDir = if ($Action -ne 'Uninstall' -and $Script:DevConfigScope -ne 'Machine') { Get-DevConfigUserStateDirectory } else { $PSScriptRoot }
if ($Script:DevConfigProgress -and $AllowUnsigned -and $progressDir -eq $PSScriptRoot) {
    # Signed runs already checked this tree; an unsigned checkout may let other users plant links here.
    try {
        Assert-DevConfigProtectedTree -Directory $PSScriptRoot
    } catch {
        Write-Warning "Progress events are off because this folder isn't protected: $($_.Exception.Message)"
        $Script:DevConfigProgress = $false
    }
}
if ($Script:DevConfigProgress) {
    $progressPath = Join-Path $progressDir "$Workload-progress.jsonl"
    $runEvent = if ($Script:DevConfigResumed) { 'run.resume' } else { 'run.start' }
    $runData = [ordered]@{ action = $Action; workload = $Workload; phaseCount = $phaseTotal; minor = $Script:DevConfigProgressMinor }
    if ($RelayMachineProgress) {
        # Started in a task from an elevated window: the machine phase has finished, so its events are copied in first,
        # its run.start among them.
        # After a restart the file already holds the events copied before it; only the rest are added.
        $machineProgress = Join-Path $PSScriptRoot "$Workload-progress.jsonl"
        $priorState = 'Other'
        if ($Script:DevConfigResumed -and [bool]$restoredRunId -and $restoredRunId -eq $Script:DevConfigRunId) {
            $priorState = Get-DevConfigProgressRunState -Path $progressPath -RunId $Script:DevConfigRunId
        }
        $continueProgress = $priorState -eq 'Mine'
        $alreadyCopied = 0
        try {
            if ($continueProgress -and (Test-Path -LiteralPath $machineProgress)) {
                $present = [Collections.Generic.HashSet[string]]::new([string[]]@([IO.File]::ReadAllLines($progressPath)))
                $alreadyCopied = @([IO.File]::ReadAllLines($machineProgress) | Where-Object { $present.Contains($_) }).Count
            }
            # A file that may hold this run's events from before the restart but can't be read isn't recreated.
            if ($priorState -ne 'Unknown') {
                $null = Copy-DevConfigMachineProgress -From $machineProgress -To $progressPath -RunId $Script:DevConfigRunId -Skip $alreadyCopied -Append:$continueProgress
            }
        } catch {
            # Progress never stops a run.
            Write-Verbose "Could not copy the machine phase's progress: $($_.Exception.Message)"
        }
        # The copy counts events even when it couldn't open the file, so the file itself shows whether it holds this
        # run. If it holds another, the user phase starts it over; if it can't be read, this phase writes no events.
        switch (Get-DevConfigProgressRunState -Path $progressPath -RunId $Script:DevConfigRunId) {
            'Mine' {
                Start-DevConfigProgress -Path $progressPath -Append
                $runEvent = $null
            }
            'Other' {
                Start-DevConfigProgress -Path $progressPath
            }
            default {
                $Script:DevConfigProgressPath = $null
                $runEvent = $null
            }
        }
    } elseif ($userDriven) {
        # The driver already copied the machine phase's events, its run.start among them.
        switch (Get-DevConfigProgressRunState -Path $progressPath -RunId $Script:DevConfigRunId) {
            'Mine' {
                Start-DevConfigProgress -Path $progressPath -Append
                $runEvent = $null
            }
            'Other' {
                Start-DevConfigProgress -Path $progressPath
            }
            default {
                $Script:DevConfigProgressPath = $null
                $runEvent = $null
            }
        }
    } else {
        # Append after the reboot only when the saved run id came back and the file holds that run, so one file never
        # mixes runs: the id is saved even when the file couldn't be started. A file that can't be read gets no events.
        $state = 'Other'
        if ($Script:DevConfigResumed -and [bool]$restoredRunId -and $restoredRunId -eq $Script:DevConfigRunId) {
            $state = Get-DevConfigProgressRunState -Path $progressPath -RunId $Script:DevConfigRunId
        }
        if ($state -eq 'Unknown') {
            $Script:DevConfigProgressPath = $null
            $runEvent = $null
        } else {
            Start-DevConfigProgress -Path $progressPath -Append:($state -eq 'Mine')
        }
    }
    if ($runEvent) {
        Write-DevConfigProgress -Event $runEvent -Data $runData
    }
}

$operation = if ($Action -eq 'Uninstall') { 'cleanup' } else { 'setup' }
$phaseNote = switch ($Script:DevConfigScope) {
    'Machine' { ', machine phase' }
    'User' { ", user phase for $([Environment]::UserName)" }
    default { '' }
}
Write-Host ''
if ($Action -eq 'Uninstall') {
    Write-Host "$workloadName cleanup -- resetting settings and removing developer tools" -ForegroundColor Cyan
    if ($definition['UninstallWarning']) {
        Write-Host $definition['UninstallWarning'] -ForegroundColor Yellow
    }
    Write-Host 'Some uninstallers may request Administrator approval.' -ForegroundColor DarkGray
} elseif ($Script:DevConfigResumed) {
    Write-Host "Welcome back. Resuming $workloadName setup ($Action$phaseNote) after the reboot..." -ForegroundColor Cyan
} elseif ($restartRequest.State -eq 'Restarted' -and $Script:DevConfigScope -ne 'User') {
    Write-Host "Welcome back. $workloadName setup ($Action$phaseNote) picks up where it left off before the restart." -ForegroundColor Cyan
} else {
    $setupNote = if ($definition['SetupNote'] -and $Script:DevConfigScope -ne 'User') { ", $($definition['SetupNote'])" } else { '' }
    Write-Host "$workloadName setup ($Action$phaseNote) -- $($phases.Count) phases$setupNote" -ForegroundColor Cyan
}
if ($Skip.Count -gt 0) {
    Write-Host "Leaving out (-Skip): $($Skip -join ', ')" -ForegroundColor DarkGray
}
if ($restartRequest.State -eq 'Unknown' -and $Script:DevConfigScope -ne 'User') {
    Write-Host "Setup can't tell whether Windows restarted since an earlier run asked for it: $($restartRequest.Reason)." -ForegroundColor Yellow
    Write-Host "  $($restartRequest.Path) is left as it is, and setup won't restart Windows by itself this run. Delete it after restarting if this keeps appearing." -ForegroundColor DarkGray
}

# The machine phase's counts, flags and notes join the user phase's in the summary that ends a driven run.
$machineChanged = 0
$machineAlreadyOk = 0
$machineFlagged = @()
$machineWaiting = @()
$machineNotes = @()
if ($handoff) {
    $machineChanged = $handoff.Changed
    $machineAlreadyOk = $handoff.AlreadyOk
    $machineFlagged = @($handoff.FlaggedSteps)
    $machineWaiting = @($handoff.RestartPendingSteps)
    $machineNotes = @($handoff.Notes)
}

if (-not $failure) {
    try {
        $phaseIndex = 0
        foreach ($phase in $phases) {
            $phaseIndex++

            # Script-scoped phase metadata avoids passing header state through every phase file.
            $Script:DevConfigPhaseIndex       = $phaseOffset + $phaseIndex
            $Script:DevConfigPhaseTotal       = $phaseTotal
            $Script:DevConfigPhaseTitle       = $phase.Title
            $Script:DevConfigPhaseHeaderShown = $false
            $Script:DevConfigPhaseId          = [IO.Path]::GetFileNameWithoutExtension($phase.File)
            $phaseData = [ordered]@{ index = $Script:DevConfigPhaseIndex; count = $phaseTotal; id = $Script:DevConfigPhaseId; title = $phase.Title }
            if ($Script:DevConfigScope -ne 'All') {
                $phaseData['scope'] = $Script:DevConfigScope.ToLowerInvariant()
            }
            Write-DevConfigProgress -Event 'phase.start' -Data $phaseData

            # An earlier phase may have opened a runspace that put the user's module folder back on the path.
            Reset-DevConfigModulePath
            Invoke-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath $PSCommandPath

            # New tool locations are visible in this process only after PATH is refreshed.
            Update-DevConfigSessionPath
        }
        $Script:DevConfigPhaseId = ''

        Show-DevConfigSilentSkipSummary
        $tally = $Script:DevConfigTally
        $flaggedSteps = @(@($machineFlagged) + @($Script:DevConfigWarnedSteps) | Select-Object -Unique)
        $waitingSteps = @(@($machineWaiting) + @($Script:DevConfigRestartPendingSteps) | Select-Object -Unique)
        $summaryParts = @("$($tally.Done + $machineChanged) changed", "$($tally.AlreadyOk + $machineAlreadyOk) already up to date")
        if ($flaggedSteps.Count -gt 0) {
            $summaryParts += "$($flaggedSteps.Count) flagged"
        }
        if ($waitingSteps.Count -gt 0) {
            $summaryParts += "$($waitingSteps.Count) waiting for a restart"
        }
        Write-Host ''
        if ($machineDriven) {
            # The user phase ends the run with the full summary.
            Write-Host "Machine phase done: $($summaryParts -join ', ')." -ForegroundColor Green
            if ($flaggedSteps.Count -gt 0) {
                Write-Host "  Flagged: $($flaggedSteps -join ', ')" -ForegroundColor Yellow
            }
        } else {
            if ($Script:DevConfigRestartRequired) {
                Write-Host "$workloadName $operation needs a restart to finish." -ForegroundColor Yellow
            } else {
                Write-Host "$workloadName $operation complete." -ForegroundColor Green
            }
            Write-Host "  $($summaryParts -join ', ')" -ForegroundColor DarkGray
            # Names are shown because the detailed flags may have scrolled off screen.
            if ($flaggedSteps.Count -gt 0) {
                Write-Host "  Flagged: $($flaggedSteps -join ', ')" -ForegroundColor Yellow
                Write-Host '  These were skipped or could not be confirmed. Running this again retries just those.' -ForegroundColor DarkGray
            }
            if ($Script:DevConfigRestartRequired) {
                Write-Host "  Waiting for a restart: $($waitingSteps -join ', ')" -ForegroundColor Yellow
                if (-not $RestartWhenNeeded) {
                    Write-Host '  Restart Windows, then run the same command again; it picks up where it left off.' -ForegroundColor Yellow
                }
            }
            # Notes raised by steps come before the workload's standing notes.
            $shownNotes = @{}
            foreach ($note in @($machineNotes) + @($Script:DevConfigNotes)) {
                if ($shownNotes.ContainsKey($note.Message)) { continue }
                $shownNotes[$note.Message] = $true
                $color = if ($note.Warning) { 'Yellow' } else { 'DarkGray' }
                Write-Host "  $($note.Message)" -ForegroundColor $color
            }
            foreach ($note in @($definition['Notes'] | Where-Object { $_ })) {
                Write-Host "  $note" -ForegroundColor DarkGray
            }
        }
    } catch {
        $failure = $_
    }
}

if ($failure) {
    Write-Host ''
    Write-Host "$workloadName $operation stopped early." -ForegroundColor Red
    Write-Host "  $($failure.Exception.Message)" -ForegroundColor Red
    $origin = $failure.InvocationInfo
    if ($origin -and $origin.ScriptName) {
        Write-Host "  ($(Split-Path -Leaf $origin.ScriptName) line $($origin.ScriptLineNumber))" -ForegroundColor DarkGray
    }
    Write-Host '  Nothing already applied was undone -- running this again picks up where it left off.' -ForegroundColor DarkGray
}

$logPath = Get-DevConfigLogPath
if ($handoff -and $handoff.LogPath) {
    Write-Host "  Machine phase log: $($handoff.LogPath)" -ForegroundColor DarkGray
}
if ($logPath) {
    Write-Host "  Full log: $logPath" -ForegroundColor DarkGray
}

# A failed run keeps any earlier request. So does a run that didn't verify every step that waited for the restart,
# whether it was flagged, skipped, or not part of this action, so a later run can't forget that Windows already
# restarted for it and ask for another restart.
$restartRequired = -not $failure -and $Script:DevConfigRestartRequired
# Only a request that saved and read back is evidence a resumed run can trust, so it gates the automatic restart.
$restartRecorded = $false
if ($Script:DevConfigScope -eq 'User') {
    # The machine phase saves the request in the install folder, which the user phase can only read.
    $restartRecorded = if ($handoff) { $handoff.RestartRecorded } else { $restartRequest.State -eq 'Pending' }
} elseif (-not $failure -and $Action -ne 'Uninstall' -and $restartRequest.State -ne 'Unknown') {
    # An unreadable request is left in place for diagnosis; this run neither overwrites nor deletes it.
    if ($restartRequired) {
        $restartRecorded = Save-DevConfigRestartRequest -Directory $PSScriptRoot -PreviousWaiting $restartRequest.Waiting
    } elseif (@($restartRequest.Waiting | Where-Object { -not $Script:DevConfigTalliedSteps.ContainsKey($_) }).Count -eq 0) {
        Clear-DevConfigRestartRequest -Directory $PSScriptRoot
    }
}
if ($restartRequired -and -not $NoRestart -and -not $restartRecorded -and -not $machineDriven) {
    Write-Host "  Setup won't restart Windows by itself without a saved restart request." -ForegroundColor Yellow
    Write-Host '  Restart Windows, then run the same command again; it picks up where it left off.' -ForegroundColor Yellow
}

$exitCode = if ($failure) { 1 } elseif ($restartRequired) { $Script:DevConfigRestartExitCode } else { 0 }
if ($Script:DevConfigScope -eq 'Machine') {
    try {
        $message = if ($failure) { $failure.Exception.Message } else { $null }
        Save-DevConfigHandoff -Directory $PSScriptRoot -ExitCode $exitCode -Message $message -RestartRequired ([bool]$restartRequired) -RestartRecorded ([bool]$restartRecorded)
    } catch {
        Write-Host "  Setup could not save the machine phase's record for the user phase: $($_.Exception.Message)" -ForegroundColor Red
        if (-not $failure) {
            $failure = $_
            $exitCode = 1
        }
    }
    # The user phase restarts Windows for a driven run; the machine phase's counts must survive that restart too.
    if ($machineDriven -and $restartRecorded -and $RestartWhenNeeded) {
        try {
            Save-DevConfigTally -Path (Get-DevConfigTallyPath -Directory $Script:DevConfigStateDir) -TerminalBackedUp $Script:DevConfigTerminalBackedUp
        } catch {
            Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

$runEnd = [ordered]@{
    status          = if ($failure) { 'failed' } else { 'completed' }
    exitCode        = $exitCode
    changed         = $Script:DevConfigTally.Done + $machineChanged
    alreadyOk       = $Script:DevConfigTally.AlreadyOk + $machineAlreadyOk
    flagged         = @(@($machineFlagged) + @($Script:DevConfigWarnedSteps) | Select-Object -Unique).Count
    restartRequired = [bool]$restartRequired
}
if ($failure) {
    $runEnd['message'] = $failure.Exception.Message
}
Write-DevConfigProgress -Event 'run.end' -Data $runEnd

Stop-DevConfigLog

# -NoRestart never restarts. -RestartWhenNeeded restarts by itself, after a countdown when there's a console;
# otherwise setup asks first, and only when someone is at the console to answer. A driven machine phase leaves the
# restart to the user phase, which ends the run.
$restarting = $false
if ($restartRequired -and $restartRecorded -and -not $NoRestart -and -not $machineDriven) {
    try {
        if ($RestartWhenNeeded) {
            $restarting = Suspend-DevConfigForReboot -ScriptPath $PSCommandPath
        } else {
            $restarting = Request-DevConfigRestart
        }
    } catch {
        Write-Host "Setup could not arrange the restart: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host 'Restart Windows, then run the same command again; it picks up where it left off.' -ForegroundColor Yellow
    }
}
# The lock is held through the question or countdown so a second run can't remove the resume task or start
# installing while Windows restarts. It is released before the final pause so another run can start while this window waits.
Exit-DevConfigSingleInstance
if ($adminTemp) {
    Remove-Item -LiteralPath $adminTemp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($restarting) {
    exit $Script:DevConfigRestartExitCode
}

# Started from an elevated window: the user phase runs as the signed-in user in a task, and its window ends the run.
if ($startsUserPhaseTask -and -not $failure) {
    $userArguments = Get-DevConfigRelaunchArguments -ScriptPath $PSCommandPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -Progress:$Script:DevConfigProgress `
        -NoWait:$NoWait -RequestElevation -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded `
        -NoRestart:$NoRestart -Scope User -RunId $Script:DevConfigRunId -RelayMachineProgress:$Script:DevConfigProgress
    try {
        $userExitCode = Invoke-DevConfigUserPhaseTask -Arguments $userArguments
    } catch {
        Write-Host "The user phase didn't run: $($_.Exception.Message)" -ForegroundColor Red
        Wait-DevConfigKeyPress
        exit 1
    }
    $color = if ($userExitCode -eq 0) { 'Green' } elseif ($userExitCode -eq $Script:DevConfigRestartExitCode) { 'Yellow' } else { 'Red' }
    Write-Host "The user phase finished with exit code $userExitCode; its window shows the summary." -ForegroundColor $color
    exit $userExitCode
}

# The elevated window owns the final pause on both the initial and resumed runs. A restart question already
# waited for an answer, so the window doesn't wait again.
if (-not $Script:DevConfigRestartQuestionAsked -and -not ($machineDriven -and -not $failure)) {
    Wait-DevConfigKeyPress
}

exit $exitCode
