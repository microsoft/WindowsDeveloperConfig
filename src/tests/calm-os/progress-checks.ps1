# Checks -Progress events without changing machine state: the step runner runs fake steps, and every
# event must agree with the console line the same step printed.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
. (Join-Path $sourceRoot 'steps\_step-runner.ps1')
. (Join-Path $sourceRoot 'steps\_elevation.ps1')

$script:passed = 0
$script:failed = 0
function Assert-Check([bool] $Condition, [string] $Label) {
    if ($Condition) {
        Microsoft.PowerShell.Utility\Write-Host "PASS  $Label" -ForegroundColor Green
        $script:passed++
    } else {
        Microsoft.PowerShell.Utility\Write-Host "FAIL  $Label" -ForegroundColor Red
        $script:failed++
    }
}

$script:console = [Collections.Generic.List[string]]::new()
function Write-Host {
    param([Parameter(Position = 0)] [object] $Object = '', [object] $ForegroundColor)
    $script:console.Add([string]$Object)
}

function Read-ProgressEvent([string] $Path) {
    @(Get-Content -LiteralPath $Path -Encoding UTF8 | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-progress-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
try {
    $path = Join-Path $work 'devconfig-progress.jsonl'

    # Off by default: nothing is written and nothing fails.
    Write-DevConfigProgress -Event 'run.start'
    Assert-Check (-not (Test-Path -LiteralPath $path)) 'No progress file without -Progress'

    $script:applied = @{}
    $steps = @(
        New-DevConfigStep -Name 'AlreadySet' -Check { $true } -Apply { }
        New-DevConfigStep -Name 'Changes' -Description 'Change a setting' -Check { $script:applied['Changes'] -eq $true } -Apply { $script:applied['Changes'] = $true }
        New-DevConfigStep -Name 'Unverified' -Check { $false } -Apply { Set-DevConfigStepUnverified -Reason 'Waiting for sign-out.' }
        New-DevConfigStep -Name 'BestEffort' -Check { $false } -Apply { throw [IO.FileNotFoundException]::new('Missing tool.') } -BestEffort
    )

    $Script:DevConfigRunId = [guid]::NewGuid().ToString('N')
    Start-DevConfigProgress -Path $path
    $Script:DevConfigPhaseId = 'registry-system'
    $Script:DevConfigPhaseTitle = 'Fixture'
    Invoke-DevConfigSteps -Steps $steps

    $events = Read-ProgressEvent $path
    Assert-Check ($events.Count -eq 7) "One step.end per step plus one step.start per applied step ($($events.Count))"
    $rawTimes = @(Get-Content -LiteralPath $path -Encoding UTF8 | ForEach-Object { [regex]::Match($_, '"ts":"([^"]+)"').Groups[1].Value })
    Assert-Check (@($events | Where-Object { $_.v -ne 1 -or $_.runId -ne $Script:DevConfigRunId }).Count -eq 0 -and
        @($rawTimes | Where-Object { $_ -notmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$' }).Count -eq 0) 'Every event has v, runId and a UTC timestamp'
    $ends = @($events | Where-Object { $_.event -eq 'step.end' })
    $byId = @{}
    foreach ($end in $ends) { $byId[$end.id] = $end }
    Assert-Check ($byId['registry-system/AlreadySet'].status -eq 'alreadyOk') 'Already-set step reports alreadyOk with a <phase>/<step> id'
    Assert-Check ($byId['registry-system/Changes'].status -eq 'changed') 'Applied step reports changed'
    Assert-Check ($byId['registry-system/Unverified'].status -eq 'flagged' -and $byId['registry-system/Unverified'].message -eq 'Waiting for sign-out.') 'Unverified step reports flagged with its reason'
    Assert-Check ($byId['registry-system/BestEffort'].status -eq 'flagged' -and $byId['registry-system/BestEffort'].hresult -eq '0x80070002') 'Best-effort failure reports flagged with its HRESULT'
    $starts = @($events | Where-Object { $_.event -eq 'step.start' })
    Assert-Check ((@($starts.id) -join ',') -eq 'registry-system/Changes,registry-system/Unverified,registry-system/BestEffort') 'Every applied step starts before it ends'
    Assert-Check ($starts[0].title -eq 'Change a setting') 'step.start carries the console description'

    # Console and events agree.
    $consoleOk = @($script:console | Where-Object { $_ -match 'already OK$' }).Count
    $consoleDone = @($script:console | Where-Object { $_ -match ' done$' }).Count
    $consoleFlagged = @($script:console | Where-Object { $_ -match '^  ! .* flagged$' }).Count
    $consoleStarted = @($script:console | Where-Object { $_ -like '  -> *' }).Count
    Assert-Check ($consoleOk -eq @($ends | Where-Object status -eq 'alreadyOk').Count -and
        $consoleDone -eq @($ends | Where-Object status -eq 'changed').Count -and
        $consoleFlagged -eq @($ends | Where-Object status -eq 'flagged').Count -and
        $consoleStarted -eq $starts.Count) 'Event counts match the console lines'
    Assert-Check ($Script:DevConfigTally.Done -eq 1 -and $Script:DevConfigTally.AlreadyOk -eq 1 -and $Script:DevConfigTally.Warned -eq 2) 'Event statuses match the run tally'

    # A step that throws reports failed, then the run stops as before.
    $plain = New-DevConfigStep -Name 'Fails' -Check { $false } -Apply { throw 'Plain failure.' }
    $stopped = $false
    try { Invoke-DevConfigSteps -Steps @($plain) } catch { $stopped = $_.Exception.Message -eq 'Plain failure.' }
    $failedEvent = (Read-ProgressEvent $path)[-1]
    Assert-Check ($stopped -and $failedEvent.status -eq 'failed' -and $failedEvent.message -eq 'Plain failure.') 'A failing step reports failed and still stops the run'
    Assert-Check (-not $failedEvent.PSObject.Properties['hresult']) 'A generic PowerShell failure carries no HRESULT'

    # After the reboot a fully done phase collapses on the console but still reports each step.
    $Script:DevConfigResumed = $true
    $script:console.Clear()
    Start-DevConfigProgress -Path $path -Append
    $before = (Read-ProgressEvent $path).Count
    Invoke-DevConfigSteps -Steps @($steps[0], $steps[1])
    $resumed = @(Read-ProgressEvent $path | Select-Object -Skip $before)
    Assert-Check ($script:console.Count -eq 0 -and $resumed.Count -eq 2 -and @($resumed | Where-Object status -ne 'alreadyOk').Count -eq 0) 'A collapsed resumed phase still reports every step as alreadyOk'
    $Script:DevConfigResumed = $false

    # A fresh run truncates; the run id survives the reboot through the tally file.
    Start-DevConfigProgress -Path $path
    Assert-Check ((Get-Item -LiteralPath $path).Length -eq 0) 'A fresh run starts a new progress file'
    $tallyPath = Join-Path $work 'devconfig-tally.json'
    $runId = $Script:DevConfigRunId
    Save-DevConfigTally -Path $tallyPath
    $Script:DevConfigRunId = $null
    Restore-DevConfigTally -Path $tallyPath
    Assert-Check ($Script:DevConfigRunId -eq $runId) 'The run id survives the reboot'

    # A reader that shares writes never blocks the run.
    $reader = [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    try {
        Write-DevConfigProgress -Event 'run.end'
        $tail = [IO.StreamReader]::new($reader).ReadToEnd()
    } finally {
        $reader.Dispose()
    }
    Assert-Check ($tail -match '"event":"run.end"') 'An event is written while a sharing reader has the file open'

    # An unwritable progress file never breaks the run.
    Start-DevConfigProgress -Path (Join-Path $work 'missing\folder\progress.jsonl')
    Assert-Check ($null -eq $Script:DevConfigProgressPath) 'A progress file that cannot be started turns progress off'
    $Script:DevConfigProgressPath = Join-Path $work 'missing\folder\progress.jsonl'
    $threw = $false
    try { Write-DevConfigProgress -Event 'run.end' } catch { $threw = $true }
    Assert-Check (-not $threw) 'A failed progress write does not fail the run'
    $Script:DevConfigProgressPath = $null
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# Relaunches keep -Progress; the Terminal font helper never gets it.
$arguments = Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Partial -Progress
Assert-Check (($arguments -join ' ') -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -Action Partial -NoElevate -Progress') "Relaunch keeps -Progress: $($arguments -join ' ')"
$arguments = Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Full -Resumed -RequestElevation -Progress -Workload winui
Assert-Check (($arguments -join ' ') -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -Action Full -Workload winui -Resumed -Progress') "Reboot resume keeps -Progress: $($arguments -join ' ')"
$arguments = Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Full
Assert-Check ($arguments -notcontains '-Progress') 'Without -Progress the command line is unchanged'
$arguments = Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -ApplyTerminalFont -Progress
Assert-Check ($arguments -notcontains '-Progress') 'The Terminal font helper never gets -Progress'

# Every bootstrap parameter block that has -PlanOnly also has -Progress, so the elevated hop keeps it.
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
$blocks = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.ParamBlockAst] }, $true))
$withPlanOnly = @($blocks | Where-Object { $_.Parameters.Name.VariablePath.UserPath -contains 'PlanOnly' })
Assert-Check ($withPlanOnly.Count -eq 4 -and @($withPlanOnly | Where-Object { $_.Parameters.Name.VariablePath.UserPath -notcontains 'Progress' }).Count -eq 0) 'Every bootstrap parameter block takes -Progress'
$devConfig = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'dev-config.ps1'), [ref]$null, [ref]$null)
Assert-Check ($devConfig.ParamBlock.Parameters.Name.VariablePath.UserPath -contains 'Progress') 'dev-config.ps1 takes -Progress'

Microsoft.PowerShell.Utility\Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
