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
# The phase file's base name, such as registry-system, prefixes step ids such as registry-system/Sudo.
$Script:DevConfigPhaseName        = ''
# -Skip ids. A step whose id is listed is never checked or applied.
$Script:DevConfigSkip             = @()
# While set, phases only record the steps they would run, in order, here; Invoke-DevConfigSteps stops them before
# any step is checked. Listing -Skip ids and the plan tests use it.
$Script:DevConfigPlanRecord       = $null
$Script:DevConfigPlanRecordDone   = $false
# 'Machine' or 'User' runs one phase of a split run; 'All' runs every step in this process. dev-config.ps1 sets it.
$Script:DevConfigScope            = 'All'
# Keep identical to bootstrap.ps1: a phase/step id such as registry-system/Sudo, or a WinGet id such as Git.Git.
$Script:DevConfigSkipIdPattern    = '^(?:[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+|[a-z0-9][a-z0-9._+-]*)$'
# A step that can only finish after Windows restarts sets this instead of failing; the run finishes the rest.
$Script:DevConfigStepRestartPending = $null
$Script:DevConfigRestartRequired    = $false
$Script:DevConfigRestartPendingSteps = @()
# True when Windows has restarted since a run asked for it, so another restart would not help.
$Script:DevConfigAfterRestart       = $false
# True when an earlier run asked for a restart that has not happened yet.
$Script:DevConfigRestartRequestPending = $false
# -Progress writes machine-readable events next to the run log; off by default.
$Script:DevConfigProgress         = $false
$Script:DevConfigProgressPath     = $null
$Script:DevConfigRunId            = $null
# Minor version of the v1 progress contract: 1 adds step.progress. run.start and run.resume carry it.
$Script:DevConfigProgressMinor    = 1
# The step being applied, which step.progress events belong to; empty outside a step's apply.
$Script:DevConfigProgressStepId   = $null
$Script:DevConfigStepProgressLast = $null
# At most this many step.progress events a second for a step; a new stage is always written.
$Script:DevConfigStepProgressPerSecond = 4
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
            # A one-byte buffer sends the bytes straight to the file, so a failed write leaves nothing for Dispose to write
            # again.
            $stream = [IO.FileStream]::new($Path, $Mode, [IO.FileAccess]::Write, [IO.FileShare]'ReadWrite, Delete', 1)
        } catch {
            # Only a sharing or lock violation (another process has the file open) clears on its own; any other error
            # would fail the same way on every attempt. PowerShell wraps a constructor's exception in
            # MethodInvocationException.
            $openError = $_.Exception
            if ($openError -is [Management.Automation.MethodInvocationException] -and $openError.InnerException) {
                $openError = $openError.InnerException
            }
            if ($openError -is [IO.IOException] -and ($openError.HResult -band 0xFFFF) -in 32, 33 -and $attempt -lt 5) {
                Start-Sleep -Milliseconds (50 * $attempt)
                continue
            }
            Write-Verbose "Could not write the progress file: $($openError.Message)"
            return $false
        }
        # Never retried once writing starts: part of the line may already be in the file, and writing it again would
        # leave it twice.
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush()
            return $true
        } catch {
            Write-Verbose "Could not write the progress file: $($_.Exception.Message)"
            return $false
        } finally {
            try { $stream.Dispose() } catch { Write-Verbose "Could not close the progress file: $($_.Exception.Message)" }
        }
    }
    return $false
}

# Whose run the progress file holds: 'Mine' when its first event carries RunId, 'Other' when it's missing, empty or
# another run's, and 'Unknown' when it stays locked or can't be read. A run appends only on 'Mine' and starts over only
# on 'Other'; on 'Unknown' it writes no events, since appending could mix runs and starting over could erase its own.
function Get-DevConfigProgressRunState {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $RunId
    )
    $first = $null
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
            try {
                $first = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false)).ReadLine()
            } finally {
                $stream.Dispose()
            }
            break
        } catch {
            $openError = $_.Exception
            if ($openError -is [Management.Automation.MethodInvocationException] -and $openError.InnerException) {
                $openError = $openError.InnerException
            }
            if ($openError -is [IO.FileNotFoundException] -or $openError -is [IO.DirectoryNotFoundException]) {
                return 'Other'
            }
            if ($openError -is [IO.IOException] -and ($openError.HResult -band 0xFFFF) -in 32, 33 -and $attempt -lt 5) {
                Start-Sleep -Milliseconds (50 * $attempt)
                continue
            }
            Write-Verbose "Could not read the progress file: $($openError.Message)"
            return 'Unknown'
        }
    }
    if (-not $first) { return 'Other' }
    try {
        $record = $first | ConvertFrom-Json
    } catch {
        return 'Other'
    }
    if ($record -is [Management.Automation.PSCustomObject] -and $null -ne $record.PSObject.Properties['runId'] -and $record.runId -eq $RunId) {
        return 'Mine'
    }
    return 'Other'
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

# How far the step being applied has got, such as a package download. Throttled; written only while a step applies,
# so a step's progress never follows its step.end.
function Write-DevConfigStepProgress {
    param(
        [Parameter(Mandatory)] [ValidateSet('downloading', 'installing')] [string] $Stage,
        [ValidateRange(0, 100)] [Nullable[int]] $Percent,
        [Nullable[long]] $Bytes,
        [Nullable[long]] $Total
    )
    $id = $Script:DevConfigProgressStepId
    if (-not $Script:DevConfigProgressPath -or -not $id) {
        return
    }
    $now = [DateTime]::UtcNow
    $last = $Script:DevConfigStepProgressLast
    if ($last -and $last.Id -eq $id -and $last.Stage -eq $Stage) {
        if ($last.Percent -eq $Percent -and $last.Bytes -eq $Bytes -and $last.Total -eq $Total) { return }
        if (($now - $last.At).TotalMilliseconds -lt (1000 / $Script:DevConfigStepProgressPerSecond)) { return }
    }
    $Script:DevConfigStepProgressLast = @{ Id = $id; Stage = $Stage; Percent = $Percent; Bytes = $Bytes; Total = $Total; At = $now }
    $data = [ordered]@{ id = $id; phase = $Script:DevConfigPhaseId; stage = $Stage }
    if ($null -ne $Percent) { $data.percent = [int]$Percent }
    if ($null -ne $Bytes) { $data.bytes = [long]$Bytes }
    if ($null -ne $Total) { $data.total = [long]$Total }
    Write-DevConfigProgress -Event 'step.progress' -Data $data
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

# HRESULTs that only name the kind of .NET or PowerShell exception, not what failed. A failed WinGet module install, for
# one, throws InvalidOperationException (0x80131509) around the module's own error code.
$Script:DevConfigGenericHResults = @(
    0
    -2147467263 # 0x80004001 E_NOTIMPL
    -2147467262 # 0x80004002 E_NOINTERFACE (InvalidCastException)
    -2147467261 # 0x80004003 E_POINTER (NullReferenceException, ArgumentNullException)
    -2147467259 # 0x80004005 E_FAIL
    -2147024809 # 0x80070057 E_INVALIDARG (ArgumentException)
    -2146233088 # 0x80131500 COR_E_EXCEPTION
    -2146233087 # 0x80131501 COR_E_SYSTEM (PowerShell's RuntimeException)
    -2146233086 # 0x80131502 COR_E_ARGUMENTOUTOFRANGE
    -2146233083 # 0x80131505 COR_E_TIMEOUT
    -2146233079 # 0x80131509 COR_E_INVALIDOPERATION
    -2146233067 # 0x80131515 COR_E_NOTSUPPORTED
    -2146233033 # 0x80131537 COR_E_FORMAT
    -2146233029 # 0x8013153B COR_E_OPERATIONCANCELED
    -2146232969 # 0x80131577 KeyNotFoundException
    -2146232828 # 0x80131604 COR_E_TARGETINVOCATION
    -2146232800 # 0x80131620 COR_E_IO
)

# The first specific HRESULT in an exception or the ones inside it, outermost first, or $null when every one is generic.
function Get-DevConfigSpecificHResult {
    param(
        [Parameter(Mandatory)] [System.Exception] $Exception
    )
    $pending = [Collections.Generic.Queue[System.Exception]]::new()
    $pending.Enqueue($Exception)
    # Bounded, in case an exception chain ever loops.
    for ($seen = 0; $pending.Count -gt 0 -and $seen -lt 32; $seen++) {
        $current = $pending.Dequeue()
        # A COMException carries the code it was given, such as a WinGet exit code, even when that equals a managed
        # exception's default; only an unset one (0, or E_FAIL from setup's own fallback) is generic.
        $explicit = $current -is [Runtime.InteropServices.COMException] -and $current.HResult -notin @(0, -2147467259)
        if ($explicit -or $current.HResult -notin $Script:DevConfigGenericHResults) {
            return $current.HResult
        }
        if ($current -is [AggregateException]) {
            foreach ($inner in $current.InnerExceptions) { $pending.Enqueue($inner) }
        } elseif ($current.InnerException) {
            $pending.Enqueue($current.InnerException)
        }
    }
    return $null
}

# hresult is left out unless the failure, or an exception inside it, carries a specific one.
function Get-DevConfigProgressFailure {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [ValidateSet('flagged', 'failed')] [string] $Status,
        [Parameter(Mandatory)] [System.Exception] $Exception
    )
    $failure = [ordered]@{ id = $Id; status = $Status; message = $Exception.Message }
    $hresult = Get-DevConfigSpecificHResult -Exception $Exception
    if ($null -ne $hresult) {
        $failure['hresult'] = '0x{0:X8}' -f $hresult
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
    if ($Script:DevConfigPhaseHeaderShown -or -not $Script:DevConfigPhaseTitle -or $null -ne $Script:DevConfigPlanRecord) {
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

# The run id a saved tally carries, without restoring or removing it; $null when there is none.
function Get-DevConfigSavedRunId {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $saved = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved -is [Management.Automation.PSCustomObject] -and $saved.PSObject.Properties['RunId'] -and
            $saved.RunId -is [string] -and $saved.RunId -match '^[0-9a-f]{32}$') {
            return $saved.RunId
        }
    } catch {
        Write-Verbose "Could not read the saved run id: $($_.Exception.Message)"
    }
    return $null
}

# Flush silent-skip counts before later output so the summary stays in context.
function Show-DevConfigSilentSkipSummary {
    if ($Script:DevConfigSilentSkips -gt 0) {
        Write-Host ''
        Write-Host "Re-checked $($Script:DevConfigSilentSkips) earlier steps -- all already OK." -ForegroundColor DarkGray
        $Script:DevConfigSilentSkips = 0
    }
}

# -Skip arrives as an array from scripts and as one comma-separated string through -File relaunches.
function ConvertTo-DevConfigSkipIds {
    param(
        [AllowNull()] [AllowEmptyCollection()] [string[]] $Skip
    )
    $ids = [Collections.Generic.List[string]]::new()
    foreach ($id in @($Skip | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        if ($id -notmatch $Script:DevConfigSkipIdPattern) {
            throw "'$id' is not a -Skip id. Use ids such as registry-system/Sudo, fonts/CascadiaFonts, or a WinGet id such as Git.Git."
        }
        if ($ids -notcontains $id) {
            $ids.Add($id)
        }
    }
    return $ids.ToArray()
}

function Get-DevConfigSkipId {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    if ($Script:DevConfigPhaseName) {
        return "$Script:DevConfigPhaseName/$Name"
    }
    return $Name
}

function Test-DevConfigSkipped {
    param(
        [AllowNull()] [AllowEmptyCollection()] [string[]] $Id
    )
    return @($Id | Where-Object { $_ -and $Script:DevConfigSkip -contains $_ }).Count -gt 0
}

function Get-DevConfigStepSkipIds {
    param(
        [Parameter(Mandatory)] $Step
    )
    $property = $Step.PSObject.Properties['SkipIds']
    if ($property -and $property.Value) {
        return @($property.Value)
    }
    return @(Get-DevConfigSkipId -Name $Step.Name)
}

# Phases call this before slow preparation, such as WinGet setup, that only their steps need.
function Test-DevConfigStepsToRun {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Steps,
        [AllowEmptyCollection()] [string[]] $Packages = @()
    )
    if ($null -ne $Script:DevConfigPlanRecord) {
        return $false
    }
    $Steps = @(Resolve-DevConfigStepList -Steps $Steps -Packages $Packages)
    $Steps = @(Select-DevConfigScopeSteps -Steps $Steps)
    if ($Script:DevConfigSkip.Count -eq 0) {
        return $Steps.Count -gt 0
    }
    return @($Steps | Where-Object { -not (Test-DevConfigSkipped -Id (Get-DevConfigStepSkipIds -Step $_)) }).Count -gt 0
}

# A phase passes the operations it implements; the definitions turn them into the steps that run. Steps passed
# outside a phase, as tests do, run as they are.
function Resolve-DevConfigStepList {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Steps,
        [AllowEmptyCollection()] [string[]] $Packages = @()
    )
    if ($Script:DevConfigPhaseName -and (Get-Command -Name 'Resolve-DevConfigPlanSteps' -CommandType Function -ErrorAction SilentlyContinue) -and
        (Test-Path -LiteralPath $Script:DevConfigDefinitionsPath -PathType Leaf)) {
        return @(Resolve-DevConfigPlanSteps -Operations $Steps -Packages $Packages)
    }
    return $Steps
}

# One operation a phase implements: how to set it up (-Install) and how to clean it up (-Uninstall). The definitions
# decide whether and when either side runs, and its id, description, and best-effort setting.
function New-DevConfigOperation {
    param(
        [Parameter(Mandatory)] [string] $Name,
        $Install,
        $Uninstall
    )
    foreach ($side in @($Install, $Uninstall)) {
        if ($null -ne $side -and $side.Name -ne $Name) {
            throw "Operation $Name builds a step named $($side.Name); name both sides after the operation."
        }
    }
    [pscustomobject]@{
        Name                 = $Name
        Install              = $Install
        Uninstall            = $Uninstall
        IsDevConfigOperation = $true
    }
}

# The machine phase runs only Machine steps and the user phase only User steps; 'All' runs every step in one process.
function Select-DevConfigScopeSteps {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Steps
    )
    if ($Script:DevConfigScope -eq 'All') {
        return $Steps
    }
    return @($Steps | Where-Object { $_.Scope -eq $Script:DevConfigScope })
}

function New-DevConfigStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [scriptblock] $Check,
        [Parameter(Mandatory)] [scriptblock] $Apply,
        [string] $Description = '',
        [object[]] $ArgumentList = @(),
        [switch] $BestEffort,
        # -Skip ids that leave the whole step out; the default is <phase>/<Name>.
        [string[]] $SkipIds,
        # -Skip ids of settings the step applies itself; the step must leave skipped ones untouched.
        [string[]] $SettingIds = @(),
        # WinGet ids of the packages the step configures or cleans up; skipping one leaves the step out too.
        [string[]] $PackageIds = @(),
        # Machine steps need administrator rights and run in the elevated machine phase. User steps change only the
        # signed-in user and run in the user phase, without administrator rights. A phase's steps take theirs from
        # definitions.json when the plan is resolved.
        [ValidateSet('Machine', 'User')] [string] $Scope = 'Machine'
    )
    if (-not $SkipIds) {
        $SkipIds = @(Get-DevConfigSkipId -Name $Name)
    }
    $SkipIds = @(@($SkipIds) + @($PackageIds | Where-Object { $_ }) | Select-Object -Unique)
    # ArgumentList is passed positionally at call time, not captured by closure.
    [pscustomobject]@{
        Name         = $Name
        Description  = $Description
        Scope        = $Scope
        Check        = $Check
        Apply        = $Apply
        ArgumentList = $ArgumentList
        BestEffort   = [bool]$BestEffort
        SkipIds      = @($SkipIds)
        SettingIds   = @($SettingIds)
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

# Marks the current step as waiting for a restart: it is neither done nor flagged, and the run ends with "restart required".
function Set-DevConfigStepRestartPending {
    param(
        [Parameter(Mandatory)] [string] $Reason
    )
    $Script:DevConfigStepRestartPending = $Reason
    $Script:DevConfigRestartRequired = $true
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
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Steps,
        # The packages phase passes the workload's packages, which decide its operations.
        [AllowEmptyCollection()] [string[]] $Packages = @()
    )

    # definitions.json decides which operations run, in what order; the phase only implements them.
    $Steps = @(Resolve-DevConfigStepList -Steps $Steps -Packages $Packages)

    if ($null -ne $Script:DevConfigPlanRecord) {
        foreach ($step in $Steps) {
            $settingIds = $step.PSObject.Properties['SettingIds']
            $planId = $step.PSObject.Properties['PlanId']
            $Script:DevConfigPlanRecord.Add([pscustomobject]@{
                    Id      = if ($planId) { $planId.Value } else { Get-DevConfigSkipId -Name $step.Name }
                    Action  = $Script:DevConfigAction
                    Scope   = [string]$step.Scope
                    SkipIds = @(@(Get-DevConfigStepSkipIds -Step $step) + @(if ($settingIds) { $settingIds.Value }) | Where-Object { $_ })
                })
        }
        $Script:DevConfigPlanRecordDone = $true
        throw 'The phase was stopped after recording its plan.'
    }

    # The other phase's steps are neither checked nor reported here.
    $Steps = @(Select-DevConfigScopeSteps -Steps $Steps)
    if ($Steps.Count -eq 0) {
        return
    }

    # Skipped steps are never checked, so nothing they own is read or changed.
    $skipped = @()
    if ($Script:DevConfigSkip.Count -gt 0) {
        $kept = @()
        foreach ($step in $Steps) {
            if (Test-DevConfigSkipped -Id (Get-DevConfigStepSkipIds -Step $step)) {
                $skipped += $step
            } else {
                $kept += $step
            }
        }
        $Steps = $kept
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
        foreach ($step in $skipped) {
            Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = Get-DevConfigStepId -Name $step.Name; status = 'skipped' })
        }
        foreach ($item in $checked) {
            Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = Get-DevConfigStepId -Name $item.Step.Name; status = 'alreadyOk' })
        }
        return
    }

    Show-DevConfigSilentSkipSummary
    Show-DevConfigPhaseHeader

    foreach ($step in $skipped) {
        Write-Host "  - $($step.Name.PadRight(22)) skipped" -ForegroundColor DarkGray
        Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = Get-DevConfigStepId -Name $step.Name; status = 'skipped' })
    }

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
        $Script:DevConfigStepRestartPending = $null
        try {
            $Script:DevConfigProgressStepId = $stepId
            try {
                & $step.Apply @stepArgs
            } finally {
                $Script:DevConfigProgressStepId = $null
                $Script:DevConfigStepProgressLast = $null
            }
            if ($Script:DevConfigStepRestartPending) {
                if ($Script:DevConfigRestartPendingSteps -notcontains $step.Name) {
                    $Script:DevConfigRestartPendingSteps += $step.Name
                }
                Clear-DevConfigStepFlag -Name $step.Name
                Write-Host "  ~ $label waiting for a restart" -ForegroundColor Yellow
                Write-Host "    $Script:DevConfigStepRestartPending" -ForegroundColor DarkGray
                Write-DevConfigProgress -Event 'step.end' -Data ([ordered]@{ id = $stepId; status = 'restartPending'; message = $Script:DevConfigStepRestartPending })
            } elseif ($Script:DevConfigStepUnverified) {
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
