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

    # A failed WinGet module install throws InvalidOperationException around the module's code: the code is reported,
    # not the wrapper's 0x80131509. -1978335107 is 0x8A15007D (APPINSTALLER_CLI_ERROR_ADMIN_CONTEXT_ACTION_PROHIBITED).
    $wrapped = New-DevConfigStep -Name 'WrappedCode' -Check { $false } -BestEffort -Apply {
        throw [InvalidOperationException]::new('winget install Example.Tool failed: refused',
            [Runtime.InteropServices.COMException]::new('refused', -1978335107))
    }
    Invoke-DevConfigSteps -Steps @($wrapped)
    $wrappedEvent = (Read-ProgressEvent $path)[-1]
    Assert-Check ($wrappedEvent.status -eq 'flagged' -and $wrappedEvent.PSObject.Properties['hresult'] -and $wrappedEvent.hresult -eq '0x8A15007D') "A wrapped failure reports the inner HRESULT: $($wrappedEvent | ConvertTo-Json -Compress)"
    $generic = New-DevConfigStep -Name 'OnlyGeneric' -Check { $false } -BestEffort -Apply {
        throw [InvalidOperationException]::new('outer', [ArgumentException]::new('inner'))
    }
    Invoke-DevConfigSteps -Steps @($generic)
    $genericEvent = (Read-ProgressEvent $path)[-1]
    Assert-Check ($genericEvent.status -eq 'flagged' -and -not $genericEvent.PSObject.Properties['hresult']) "Only generic codes all the way in: no HRESULT: $($genericEvent | ConvertTo-Json -Compress)"
    $aggregate = [AggregateException]::new([Exception[]]@([InvalidOperationException]::new('a'), [IO.FileNotFoundException]::new('b')))
    Assert-Check ((Get-DevConfigSpecificHResult -Exception $aggregate) -eq -2147024894) 'Every inner exception of an AggregateException is searched'
    # A code a COMException was given (a WinGet exit code, say) is kept even when it equals a managed default.
    Assert-Check ((Get-DevConfigSpecificHResult -Exception ([InvalidOperationException]::new('x', [Runtime.InteropServices.COMException]::new('y', -2147024809)))) -eq -2147024809 -and
        $null -eq (Get-DevConfigSpecificHResult -Exception ([ArgumentException]::new('z')))) 'A COMException keeps an explicit E_INVALIDARG; an ArgumentException''s default is dropped'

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

    # Only a sharing or lock violation is waited out. Any other error fails at once instead of costing about 0.8 s per
    # event, every event.
    $badName = Join-Path $work ('x' * 300 + '.jsonl')
    # The first failure is slow in Windows PowerShell whatever the code does, so it isn't timed.
    $null = Write-DevConfigProgressBytes -Path $badName -Mode Append -Bytes ([byte[]](65, 10))
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $wrote = Write-DevConfigProgressBytes -Path $badName -Mode Append -Bytes ([byte[]](65, 10))
    $timer.Stop()
    Assert-Check (-not $wrote -and $timer.ElapsedMilliseconds -lt 400) "An error that can't clear isn't retried ($($timer.ElapsedMilliseconds) ms; the four retries took at least 500)"

    # A reader that doesn't share writes is waited out, and the line lands once.
    $locked = Join-Path $work 'locked.jsonl'
    [IO.File]::WriteAllText($locked, '')
    $ready = Join-Path $work 'locked.ready'
    $holder = "`$s = [IO.FileStream]::new('$locked', 'Open', 'Read', 'Read'); [IO.File]::WriteAllText('$ready', ''); Start-Sleep -Milliseconds 250; `$s.Dispose()"
    $holderProcess = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand',
        ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($holder))) -PassThru -WindowStyle Hidden
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
    $wrote = Write-DevConfigProgressBytes -Path $locked -Mode Append -Bytes ([Text.Encoding]::ASCII.GetBytes("{`"event`":`"x`"}`n"))
    $holderProcess.WaitForExit()
    Assert-Check ((Test-Path -LiteralPath $ready) -and $wrote -and [IO.File]::ReadAllText($locked) -ceq "{`"event`":`"x`"}`n") 'A sharing violation is retried until the reader closes the file, and the line is written once'

    # A run appends only to a file whose first event is its own.
    $owned = Join-Path $work 'owned.jsonl'
    $mine = 'a' * 32
    Assert-Check ((Get-DevConfigProgressRunState -Path $owned -RunId $mine) -eq 'Other') 'A missing file is no run''s'
    [IO.File]::WriteAllText($owned, '')
    Assert-Check ((Get-DevConfigProgressRunState -Path $owned -RunId $mine) -eq 'Other') 'An empty file is no run''s'
    [IO.File]::WriteAllText($owned, "{`"v`":1,`"runId`":`"$('b' * 32)`",`"event`":`"run.start`"}`n{`"v`":1,`"runId`":`"$mine`",`"event`":`"run.start`"}`n")
    Assert-Check ((Get-DevConfigProgressRunState -Path $owned -RunId $mine) -eq 'Other') 'A file another run started is not this run''s'
    [IO.File]::WriteAllText($owned, "{`"v`":1,`"runId`":`"$mine`",`"event`":`"run.start`"}`n")
    Assert-Check ((Get-DevConfigProgressRunState -Path $owned -RunId $mine) -eq 'Mine') 'A file this run started is its own'

    # A file another program holds without sharing reads is never taken for another run's, which would start it over
    # and erase this run's events: a brief hold is waited out, a long one is 'Unknown'.
    foreach ($case in @(@{ Hold = 150; Expected = 'Mine' }, @{ Hold = 3000; Expected = 'Unknown' })) {
        $heldReady = Join-Path $work "held-$($case.Hold).ready"
        $heldBy = "`$s = [IO.FileStream]::new('$owned', 'Open', 'ReadWrite', 'None'); [IO.File]::WriteAllText('$heldReady', ''); Start-Sleep -Milliseconds $($case.Hold); `$s.Dispose()"
        $heldProcess = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand',
            ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($heldBy))) -PassThru -WindowStyle Hidden
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath $heldReady) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
        $state = Get-DevConfigProgressRunState -Path $owned -RunId $mine
        $heldProcess.WaitForExit()
        Assert-Check ((Test-Path -LiteralPath $heldReady) -and $state -eq $case.Expected) "A file held without sharing for $($case.Hold) ms reads as $($case.Expected) ($state)"
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- step.progress: package progress between a step's start and end, throttled, never after its end
. (Join-Path $sourceRoot 'steps\_environment.ps1')
. (Join-Path $sourceRoot 'steps\_retry.ps1')
. (Join-Path $sourceRoot 'steps\_winget.ps1')
$progressWork = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-step-progress-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $progressWork
try {
    $progressPath = Join-Path $progressWork 'devconfig-progress.jsonl'
    $Script:DevConfigRunId = [guid]::NewGuid().ToString('N')
    Start-DevConfigProgress -Path $progressPath
    $Script:DevConfigPhaseId = 'packages'
    $script:downloaded = $false
    $download = New-DevConfigStep -Name 'Git' -Check { $script:downloaded } -Apply {
        Write-DevConfigStepProgress -Stage downloading -Percent 0 -Bytes 0 -Total 1000
        foreach ($i in 1..50) { Write-DevConfigStepProgress -Stage downloading -Percent $i -Bytes ($i * 10) -Total 1000 }
        Start-Sleep -Milliseconds 300
        Write-DevConfigStepProgress -Stage downloading -Percent 60 -Bytes 600 -Total 1000
        Write-DevConfigStepProgress -Stage downloading -Percent 60 -Bytes 600 -Total 1000
        Write-DevConfigStepProgress -Stage installing -Percent 10
        $script:downloaded = $true
    }
    Invoke-DevConfigSteps -Steps @($download)
    Write-DevConfigStepProgress -Stage installing -Percent 100
    $events = Read-ProgressEvent $progressPath
    $progress = @($events | Where-Object event -eq 'step.progress')
    $endAt = [array]::IndexOf(@($events.event), 'step.end')
    Assert-Check ($events[0].event -eq 'step.start' -and $endAt -eq $events.Count - 1) 'step.progress events sit between step.start and step.end, and none is written after step.end'
    $first = $progress[0]
    Assert-Check ((@($first.PSObject.Properties.Name) -join ',') -eq 'v,ts,runId,event,id,phase,stage,percent,bytes,total' -and
        $first.v -eq 1 -and $first.id -eq 'packages/Git' -and $first.phase -eq 'packages' -and $first.stage -eq 'downloading' -and
        $first.percent -eq 0 -and $first.bytes -eq 0 -and $first.total -eq 1000) "step.progress has id, phase, stage, percent, bytes and total: $($first | ConvertTo-Json -Compress)"
    $installing = @($progress | Where-Object stage -eq 'installing')
    Assert-Check ($installing.Count -eq 1 -and $installing[0].percent -eq 10 -and -not $installing[0].PSObject.Properties['bytes']) 'A new stage is written at once, without fields it lacks'
    Assert-Check ($progress.Count -ge 3 -and $progress.Count -le 8) "Fifty-odd updates in well under a second are throttled ($($progress.Count) written)"
    $downloads = @($progress | Where-Object stage -eq 'downloading')
    $tooClose = for ($i = 1; $i -lt $downloads.Count; $i++) {
        # PowerShell 7's ConvertFrom-Json already turns ts into a DateTime; 5.1 leaves the string. A cast handles both.
        $gap = ([DateTime]$downloads[$i].ts - [DateTime]$downloads[$i - 1].ts).TotalMilliseconds
        if ($gap -lt 240) { $gap }
    }
    Assert-Check (@($tooClose).Count -eq 0 -and @($downloads | Where-Object percent -eq 60).Count -eq 1) 'Updates of one stage are at least a quarter second apart, and a repeat is dropped'

    # Microsoft.WinGet.Client's records: "<MB> MB / <MB> MB" while downloading, else the state name.
    $parsed = ConvertFrom-DevConfigWinGetProgressRecord -Status '12.5 MB / 100.0 MB' -Percent 12
    Assert-Check ($parsed.Stage -eq 'downloading' -and $parsed.Bytes -eq 13107200 -and $parsed.Total -eq 104857600 -and $parsed.Percent -eq 12) 'A download record gives bytes and total'
    Assert-Check ((ConvertFrom-DevConfigWinGetProgressRecord -Status '1,5 MB / 2,0 MB' -Percent 75).Bytes -eq 1572864) 'A decimal comma still parses'
    $installRecord = ConvertFrom-DevConfigWinGetProgressRecord -Status 'Installing' -Percent 30
    Assert-Check ($installRecord.Stage -eq 'installing' -and $installRecord.Percent -eq 30 -and -not $installRecord.ContainsKey('Bytes')) 'An installing record gives its percent'
    Assert-Check ($null -eq (ConvertFrom-DevConfigWinGetProgressRecord -Status 'Queued' -Percent -1) -and
        -not (ConvertFrom-DevConfigWinGetProgressRecord -Status 'Downloading' -Percent -1).ContainsKey('Percent')) 'Other states are dropped, and an unknown percent is left out'

    # End to end: the module's progress records cross from the child process to step.progress events.
    $moduleFolder = Join-Path $progressWork 'module'
    $null = New-Item -ItemType Directory -Path $moduleFolder
    $moduleCode = @(
        'function Install-WinGetPackage {'
        '    param($Id, $Source, $Mode, $MatchOption)'
        '    Write-Progress -Activity "Installing $Id" -Status "1.0 MB / 4.0 MB" -PercentComplete 25'
        '    Start-Sleep -Milliseconds 400'
        '    Write-Progress -Activity "Installing $Id" -Status "Installing" -PercentComplete 50'
        '    Start-Sleep -Milliseconds 400'
        '    $r = [pscustomobject]@{ Status = "Ok"; ExtendedErrorCode = $null }'
        '    $r | Add-Member ScriptMethod Succeeded { $true }'
        '    $r | Add-Member ScriptMethod ErrorMessage { "" }'
        '    $r'
        '}'
    )
    Set-Content -LiteralPath (Join-Path $moduleFolder 'Microsoft.WinGet.Client.psm1') -Value $moduleCode
    $script:fakeManifest = Join-Path $moduleFolder 'Microsoft.WinGet.Client.psd1'
    New-ModuleManifest -Path $script:fakeManifest -RootModule 'Microsoft.WinGet.Client.psm1' -FunctionsToExport '*'
    function Get-DevConfigWinGetModuleManifest { $script:fakeManifest }
    $Script:DevConfigWinGetMode = 'Module'
    Start-DevConfigProgress -Path $progressPath
    $script:installed = $false
    $install = New-DevConfigStep -Name 'Fake' -Check { $script:installed } -Apply { Install-DevConfigWingetPackage -Id 'Example.Fake'; $script:installed = $true }
    Invoke-DevConfigSteps -Steps @($install)
    $relayed = @(Read-ProgressEvent $progressPath | Where-Object event -eq 'step.progress')
    Assert-Check ($relayed.Count -eq 2 -and $relayed[0].id -eq 'packages/Fake' -and $relayed[0].stage -eq 'downloading' -and $relayed[0].percent -eq 25 -and
        $relayed[0].bytes -eq 1048576 -and $relayed[0].total -eq 4194304 -and $relayed[1].stage -eq 'installing' -and $relayed[1].percent -eq 50) "The WinGet module's progress reaches step.progress: $($relayed | ConvertTo-Json -Compress)"
} finally {
    $Script:DevConfigProgressPath = $null
    Remove-Item -LiteralPath $progressWork -Recurse -Force -ErrorAction SilentlyContinue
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
