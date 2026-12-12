<#
.SYNOPSIS
  Runs named setup steps, applying only the steps that are not already complete.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# [char] avoids a literal multi-byte glyph that Windows PowerShell 5.1 can misread without a BOM.
$Script:DevConfigCheckMark = [char]0x2713

# Defaults allow the step runner to load before the orchestrator sets run state.
$Script:DevConfigResumed     = $false
$Script:DevConfigAction      = 'Full'
$Script:DevConfigWorkload    = 'devconfig'
$Script:DevConfigTally       = @{ Done = 0; AlreadyOk = 0; Warned = 0 }
$Script:DevConfigTalliedSteps = @{}
# Persist flagged names so a blocked step is counted once across the reboot.
$Script:DevConfigWarnedSteps      = @()
$Script:DevConfigSilentSkips      = 0
$Script:DevConfigStepUnverified   = $null
$Script:DevConfigPhaseIndex       = 0
$Script:DevConfigPhaseTotal       = 0
$Script:DevConfigPhaseTitle       = ''
$Script:DevConfigPhaseHeaderShown = $false
# A workload that reuses part of a shared phase names the steps it wants; null runs them all.
$Script:DevConfigPhaseSteps       = $null
# Notes collected during the run print with the final summary so they do not scroll away.
$Script:DevConfigNotes            = @()
# -Progress writes machine-readable events next to the run log; off by default.
$Script:DevConfigProgress         = $false
$Script:DevConfigProgressPath     = $null
$Script:DevConfigRunId            = $null
# Phase file base name, so step ids match the catalog's <phase>/<step> ids.
$Script:DevConfigPhaseId          = ''

# Shares read, write and delete so a reader polling the file never blocks the run, and retries
# briefly when a reader opened it without sharing writes. Returns whether the bytes were written.
function Write-DevConfigProgressBytes {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [IO.FileMode] $Mode,
        [byte[]] $Bytes = @()
    )
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($Path, $Mode, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete')
            try {
                $stream.Write($Bytes, 0, $Bytes.Length)
            } finally {
                $stream.Dispose()
            }
            return $true
        } catch [IO.DirectoryNotFoundException] {
            Write-Verbose "Could not write the progress file: $($_.Exception.Message)"
            return $false
        } catch [IO.IOException] {
            # A sharing violation clears as soon as the reader closes the file.
            Start-Sleep -Milliseconds (50 * $attempt)
        } catch {
            Write-Verbose "Could not write the progress file: $($_.Exception.Message)"
            return $false
        }
    }
    Write-Verbose "Could not write the progress file: $Path stayed locked."
    return $false
}

# Truncates the file on a fresh run and appends after the reboot, like the run log.
function Start-DevConfigProgress {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [switch] $Append
    )
    $mode = if ($Append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
    $Script:DevConfigProgressPath = if (Write-DevConfigProgressBytes -Path $Path -Mode $mode) { $Path } else { $null }
}

# One JSON object per line. Writing progress never fails the run.
function Write-DevConfigProgress {
    param(
        [Parameter(Mandatory)] [string] $Event,
        [System.Collections.IDictionary] $Data = @{}
    )
    if (-not $Script:DevConfigProgressPath) {
        return
    }
    $record = [ordered]@{
        v     = 1
        ts    = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [Globalization.CultureInfo]::InvariantCulture)
        runId = $Script:DevConfigRunId
        event = $Event
    }
    foreach ($key in $Data.Keys) {
        $record[$key] = $Data[$key]
    }
    try {
        $line = ($record | ConvertTo-Json -Compress -Depth 5) + "`n"
        $null = Write-DevConfigProgressBytes -Path $Script:DevConfigProgressPath -Mode Append -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($line))
    } catch {
        Write-Verbose "Could not write a progress event: $($_.Exception.Message)"
    }
}

function Get-DevConfigStepId {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    if ($Script:DevConfigPhaseId) {
        return "$Script:DevConfigPhaseId/$Name"
    }
    return $Name
}

# Generic .NET and PowerShell exceptions carry no useful HRESULT, so only specific ones are reported.
function Get-DevConfigProgressFailure {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [ValidateSet('flagged', 'failed')] [string] $Status,
        [Parameter(Mandatory)] [System.Exception] $Exception
    )
    $failure = [ordered]@{ id = $Id; status = $Status; message = $Exception.Message }
    if ($Exception.HResult -notin @(0, -2146233088, -2146233087)) {
        $failure['hresult'] = '0x{0:X8}' -f $Exception.HResult
    }
    return $failure
}

function Write-DevConfigPhaseHeader {
    param(
        [Parameter(Mandatory)] [int] $Index,
        [Parameter(Mandatory)] [int] $Total,
        [Parameter(Mandatory)] [string] $Title
    )
    Write-Host ''
    Write-Host "Phase $Index/$Total -- $Title" -ForegroundColor Cyan
}

# The guard lets phases print early without a duplicate header.
function Show-DevConfigPhaseHeader {
    if ($Script:DevConfigPhaseHeaderShown -or -not $Script:DevConfigPhaseTitle) {
        return
    }
    Write-DevConfigPhaseHeader -Index $Script:DevConfigPhaseIndex -Total $Script:DevConfigPhaseTotal -Title $Script:DevConfigPhaseTitle
    $Script:DevConfigPhaseHeaderShown = $true
}

# Each workload keeps its own progress file so one workload's resume cannot absorb another's tally.
function Get-DevConfigTallyPath {
    param(
        [Parameter(Mandatory)] [string] $Directory
    )
    return (Join-Path $Directory "$Script:DevConfigWorkload-tally.json")
}

# Save progress and Terminal backup tracking across the reboot.
function Save-DevConfigTally {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [string[]] $TerminalBackedUp = @()
    )
    try {
        $state = [pscustomobject]@{
            Done             = $Script:DevConfigTally.Done
            AlreadyOk        = $Script:DevConfigTally.AlreadyOk
            TalliedSteps     = $Script:DevConfigTalliedSteps
            WarnedSteps      = ($Script:DevConfigWarnedSteps -join ',')
            TerminalBackedUp = @($TerminalBackedUp)
            RunId            = $Script:DevConfigRunId
        }
        $state | ConvertTo-Json -Compress | Set-Content -LiteralPath $Path -Encoding UTF8
    } catch {
        throw "Could not save setup progress before reboot: $($_.Exception.Message)"
    }
}

# Unknown backup state prevents resumed Terminal changes from overwriting an original.
function Restore-DevConfigTally {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    $Script:DevConfigTerminalBackedUp = $null
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    try {
        $saved = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.PSObject.Properties['TerminalBackedUp'] -and $null -ne $saved.TerminalBackedUp) {
            $backupPaths = @($saved.TerminalBackedUp)
            if (@($backupPaths | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
                throw 'The saved Terminal backup paths are invalid.'
            }
            $Script:DevConfigTerminalBackedUp = $backupPaths
        }
        $Script:DevConfigTally.Done      += [int]$saved.Done
        $Script:DevConfigTally.AlreadyOk += [int]$saved.AlreadyOk
        if ($saved.PSObject.Properties['TalliedSteps']) {
            foreach ($property in $saved.TalliedSteps.PSObject.Properties) {
                $Script:DevConfigTalliedSteps[$property.Name] = [string]$property.Value
            }
        }
        if ($saved.WarnedSteps) {
            foreach ($name in ($saved.WarnedSteps -split ',')) {
                if ($Script:DevConfigWarnedSteps -notcontains $name) {
                    $Script:DevConfigWarnedSteps += $name
                }
            }
        }
        $Script:DevConfigTally.Warned = $Script:DevConfigWarnedSteps.Count
        # Keep one progress run id across the reboot.
        if ($saved.PSObject.Properties['RunId'] -and $saved.RunId -is [string] -and $saved.RunId -match '^[0-9a-f]{32}$') {
            $Script:DevConfigRunId = $saved.RunId
        }
    } catch {
        Write-Warning "Could not restore setup progress after reboot: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    }
}

# Flush silent-skip counts before later output so the summary stays in context.
function Show-DevConfigSilentSkipSummary {
    if ($Script:DevConfigSilentSkips -gt 0) {
        Write-Host ''
        Write-Host "Re-checked $($Script:DevConfigSilentSkips) earlier steps -- all already OK." -ForegroundColor DarkGray
        $Script:DevConfigSilentSkips = 0
    }
}

function New-DevConfigStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [scriptblock] $Check,
        [Parameter(Mandatory)] [scriptblock] $Apply,
        [string] $Description = '',
        [object[]] $ArgumentList = @(),
        [switch] $BestEffort
    )
    # ArgumentList is passed positionally at call time, not captured by closure.
    [pscustomobject]@{
        Name         = $Name
        Description  = $Description
        Check        = $Check
        Apply        = $Apply
        ArgumentList = $ArgumentList
        BestEffort   = [bool]$BestEffort
    }
}

# Deduplicate flags and keep them on the main stream so resume output shows them immediately.
function Write-DevConfigStepFlag {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [string] $Message
    )
    $previous = $Script:DevConfigTalliedSteps[$Name]
    if ($previous) {
        $Script:DevConfigTally[$previous]--
        $Script:DevConfigTalliedSteps.Remove($Name)
    }
    if ($Script:DevConfigWarnedSteps -notcontains $Name) {
        $Script:DevConfigWarnedSteps += $Name
    }
    $Script:DevConfigTally.Warned = $Script:DevConfigWarnedSteps.Count
    Write-Host "  ! $Label flagged" -ForegroundColor Yellow
    Write-Host "    $Message" -ForegroundColor Yellow
}

# Drop a flag once the step verifies, so a pre-reboot warning does not outlive the problem.
function Clear-DevConfigStepFlag {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    if ($Script:DevConfigWarnedSteps -notcontains $Name) {
        return
    }
    $Script:DevConfigWarnedSteps = @($Script:DevConfigWarnedSteps | Where-Object { $_ -ne $Name })
    $Script:DevConfigTally.Warned = $Script:DevConfigWarnedSteps.Count
}

# Steps use notes for follow-ups the user must do after the run, such as a restart an installer requested.
function Add-DevConfigNote {
    param(
        [Parameter(Mandatory)] [string] $Message,
        [switch] $Warning
    )
    if (@($Script:DevConfigNotes | Where-Object { $_.Message -eq $Message }).Count -gt 0) {
        return
    }
    $Script:DevConfigNotes += [pscustomobject]@{ Message = $Message; Warning = [bool]$Warning }
}

# Allows unverified work to be flagged without failing the run when confirmation lags the apply action.
function Set-DevConfigStepUnverified {
    param(
        [Parameter(Mandatory)] [string] $Reason
    )
    $Script:DevConfigStepUnverified = $Reason
}

function Set-DevConfigStepTally {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [ValidateSet('Done', 'AlreadyOk')] [string] $State
    )
    $previous = $Script:DevConfigTalliedSteps[$Name]
    if ($previous -eq 'Done' -or $previous -eq $State) {
        return
    }
    if ($previous) {
        $Script:DevConfigTally[$previous]--
    }
    $Script:DevConfigTally[$State]++
    $Script:DevConfigTalliedSteps[$Name] = $State
}

function Invoke-DevConfigSteps {
    param(
        [Parameter(Mandatory)] [object[]] $Steps
    )

    if ($Script:DevConfigPhaseSteps) {
        # Every selected name must exist, so a misspelled step fails instead of being skipped.
        $names = @($Steps | ForEach-Object { $_.Name })
        $unknown = @($Script:DevConfigPhaseSteps | Where-Object { $names -notcontains $_ })
        if ($unknown.Count -gt 0) {
            throw "The '$Script:DevConfigPhaseTitle' phase has no step named $($unknown -join ', '). Its steps are $($names -join ', ')."
        }
        $Steps = @($Steps | Where-Object { $Script:DevConfigPhaseSteps -contains $_.Name })
    }

    # Fresh runs print before slow checks so the console shows why it is waiting.
    if (-not $Script:DevConfigResumed) {
        Show-DevConfigPhaseHeader
        Write-Host "  Checking what's already set up..." -ForegroundColor DarkGray
    }

    # Checks run before output so no-op resumed phases collapse; @() preserves StrictMode array behavior.
    $checked = @(foreach ($step in $Steps) {
        $alreadyDone = $false
        try {
            # Splat (@) needs a plain variable, not a property-access expression.
            $stepArgs = $step.ArgumentList
            $alreadyDone = [bool](& $step.Check @stepArgs)
        } catch {
            Write-Host "  ? $($step.Name): couldn't tell whether this was already done ($($_.Exception.Message)); doing it anyway." -ForegroundColor DarkYellow
        }
        # Tally before printing so collapsed phases still count.
        if ($alreadyDone) {
            Set-DevConfigStepTally -Name $step.Name -State AlreadyOk
            # Clearing here also covers resumed phases that return before the reporting loop.
            Clear-DevConfigStepFlag -Name $step.Name
        }
        [pscustomobject]@{ Step = $step; AlreadyDone = $alreadyDone }
    })

    # After a reboot, collapse a fully no-op phase into a running count instead of repeating every step.
    $allAlreadyOk = -not ($checked | Where-Object { -not $_.AlreadyDone })
    if ($Script:DevConfigResumed -and $allAlreadyOk) {
        $Script:DevConfigSilentSkips += $checked.Count
        foreach ($item in $checked) {
            Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = Get-DevConfigStepId -Name $item.Step.Name; status = 'alreadyOk' })
        }
        return
    }

    Show-DevConfigSilentSkipSummary
    Show-DevConfigPhaseHeader

    foreach ($item in $checked) {
        $step     = $item.Step
        $stepArgs = $step.ArgumentList
        $label    = $step.Name.PadRight(22)
        $stepId   = Get-DevConfigStepId -Name $step.Name

        if ($item.AlreadyDone) {
            Write-Host "  $Script:DevConfigCheckMark $label already OK" -ForegroundColor DarkGray
            Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = $stepId; status = 'alreadyOk' })
            continue
        }

        # Print before slow apply work so the console shows current progress.
        $what = if ($step.Description) { $step.Description } else { $step.Name }
        Write-Host "  -> $what..." -ForegroundColor DarkCyan
        Write-DevConfigProgress -Event 'step.start' -Data ([ordered]@{ id = $stepId; title = $what })

        # BestEffort steps flag and continue instead of blocking the whole run.
        $Script:DevConfigStepUnverified = $null
        try {
            & $step.Apply @stepArgs
            if ($Script:DevConfigStepUnverified) {
                Write-DevConfigStepFlag -Name $step.Name -Label $label -Message $Script:DevConfigStepUnverified
                Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = $stepId; status = 'flagged'; message = $Script:DevConfigStepUnverified })
            } elseif (-not [bool](& $step.Check @stepArgs)) {
                throw "ran, but the follow-up check still says it isn't done."
            } else {
                Set-DevConfigStepTally -Name $step.Name -State Done
                Clear-DevConfigStepFlag -Name $step.Name
                Write-Host "  $Script:DevConfigCheckMark $label done" -ForegroundColor Green
                Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = $stepId; status = 'changed' })
            }
        } catch {
            if ($step.BestEffort) {
                Write-DevConfigStepFlag -Name $step.Name -Label $label -Message "$($_.Exception.Message) (best-effort step, continuing)"
                Write-DevConfigProgress -Event 'step.end' -Data (Get-DevConfigProgressFailure -Id $stepId -Status flagged -Exception $_.Exception)
            } else {
                Write-DevConfigProgress -Event 'step.end' -Data (Get-DevConfigProgressFailure -Id $stepId -Status failed -Exception $_.Exception)
                throw
            }
        }
    }
}
