# Checks the split of setup into a machine phase and a user phase: which phase each step runs in, the hand-off record,
# the progress relay, and a real split run of dev-config.ps1 on a fixture workload. Nothing here elevates.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\windows-dev-config')).Path
$stepsDirectory = Join-Path $sourceRoot 'steps'
. (Join-Path $stepsDirectory '_console.ps1')
. (Join-Path $stepsDirectory '_step-runner.ps1')
. (Join-Path $stepsDirectory '_elevation.ps1')
. (Join-Path $stepsDirectory '_reboot-resume.ps1')
. (Join-Path $stepsDirectory '_registry.ps1')
. (Join-Path $stepsDirectory '_environment.ps1')
. (Join-Path $stepsDirectory '_retry.ps1')
. (Join-Path $stepsDirectory '_terminal.ps1')
. (Join-Path $stepsDirectory '_winget.ps1')
. (Join-Path $stepsDirectory '_pwsh-bootstrap.ps1')
. (Join-Path $stepsDirectory '_definitions.ps1')
. (Join-Path $stepsDirectory '_workload.ps1')
. (Join-Path $stepsDirectory '_phases.ps1')

$script:passed = 0
$script:failed = 0
function Check([string] $Name, [scriptblock] $Action) {
    try {
        & $Action
        Write-Host "PASS  $Name" -ForegroundColor Green
        $script:passed++
    } catch {
        Write-Host "FAIL  ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    }
}
function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

$orchestrator = Join-Path $sourceRoot 'dev-config.ps1'

# Every step id of a workload's action with the phase it runs in, from the plan the phases record.
function Get-StepScopes([string] $Workload, [string] $Action) {
    $Script:DevConfigWorkload = $Workload
    $scopes = [ordered]@{}
    foreach ($record in @(Get-DevConfigWorkloadPlan -Workload $Workload -Actions @($Action) -OrchestratorPath $orchestrator)) {
        $scopes[$record.Id] = $record.Scope
    }
    return $scopes
}

$expectedUserSteps = @(
    'packages/UV', 'packages/PythonRuntime', 'packages/PowerToysAOT'
    'registry-explorer/ShowFileExtensions', 'registry-explorer/ShowHiddenFiles', 'registry-explorer/FullPathTitlebar',
    'registry-explorer/OpenThisPC', 'registry-explorer/FrequentFolders', 'registry-explorer/FrequentFiles',
    'registry-explorer/RecommendedFiles', 'registry-explorer/TipsOff', 'registry-explorer/DetailsContainer'
    'registry-taskbar-search/DoNotDisturb', 'registry-taskbar-search/BluetoothOff', 'registry-taskbar-search/EndTask',
    'registry-taskbar-search/SearchHighlightOff', 'registry-taskbar-search/StartRecommendations',
    'registry-taskbar-search/StartAccountNotifications'
    'fonts/CascadiaDefaultFont', 'terminal/DarkTheme', 'terminal/Ps7DefaultProfile', 'powershell-profile/OhMyPoshProfile'
    'copilot/GitHubCopilotProfile', 'copilot/WinUITemplates', 'copilot/WinSkillsMarketplace', 'copilot/WinUIPlugin'
    'wsl/WslUbuntu'
)

Check 'Full setup runs exactly the per-user steps in the user phase and the rest in the machine phase' {
    $scopes = Get-StepScopes -Workload 'devconfig' -Action 'Full'
    $user = @($scopes.Keys | Where-Object { $scopes[$_] -eq 'User' } | Sort-Object)
    $missing = @($expectedUserSteps | Where-Object { $user -notcontains $_ })
    $extra = @($user | Where-Object { $expectedUserSteps -notcontains $_ })
    Assert ($missing.Count -eq 0 -and $extra.Count -eq 0) "User phase differs. Missing: $($missing -join ', '); extra: $($extra -join ', ')"
    $other = @($scopes.Keys | Where-Object { $scopes[$_] -notin @('Machine', 'User') })
    Assert ($other.Count -eq 0) "Steps without a phase: $($other -join ', ')"
    foreach ($id in 'prerequisites/PowerShell7', 'prerequisites/WinGet', 'packages/Git', 'packages/nvmForNode', 'packages/NvmPathVariables',
        'registry-system/LongPaths', 'registry-taskbar-search/WebSearchOff', 'registry-taskbar-search/WidgetServiceOff',
        'fonts/CascadiaFonts', 'wsl/WslComponents') {
        Assert ($scopes[$id] -eq 'Machine') "$id should run in the machine phase, not '$($scopes[$id])'."
    }
}

Check 'Every workload step that runs a per-user tool is in the user phase' {
    $perUser = @('copilot/WinSkillsMarketplace', 'copilot/WinUIPlugin', 'copilot/WinUITemplates', 'rust-toolchain/RustStableToolchain',
        'typescript/TypeScriptCompiler', 'vscode-extensions/VSCodeExtensions', 'powershell-analyzer/PowerShellAnalyzerSettings',
        'packages/PythonRuntime', 'packages/UV')
    $seen = @{}
    foreach ($workload in @((Get-DevConfigDefinitions)['workloads'] | Where-Object { $_['kind'] -eq 'devconfig' })) {
        foreach ($action in @($workload['actions'] | Where-Object { $_ -ne 'Uninstall' })) {
            $scopes = Get-StepScopes -Workload $workload['id'] -Action $action
            foreach ($id in $scopes.Keys) {
                if ($perUser -contains $id) {
                    Assert ($scopes[$id] -eq 'User') "$($workload['id']) $action runs $id in the $($scopes[$id]) phase."
                    $seen[$id] = $true
                }
            }
        }
    }
    $unseen = @($perUser | Where-Object { -not $seen.ContainsKey($_) })
    Assert ($unseen.Count -eq 0) "No workload ran $($unseen -join ', '), so this check proves nothing about it."
}

Check 'Partial setup lists the machine and user phases in order' {
    $Script:DevConfigAction = 'Partial'
    $Script:DevConfigWorkload = 'devconfig'
    $phases = @((Get-DevConfigWorkload -Workload devconfig -Action Partial)['Phases'])
    foreach ($phase in $phases) { . (Join-Path $stepsDirectory $phase['File']) }
    $result = @(Get-DevConfigWorkloadPhaseScopes -Phases $phases -OrchestratorPath $orchestrator)
    $machine = @($result | Where-Object { $_.Scopes -contains 'Machine' } | ForEach-Object { $_.Phase.File }) -join ','
    $user = @($result | Where-Object { $_.Scopes -contains 'User' } | ForEach-Object { $_.Phase.File }) -join ','
    Assert ($machine -eq 'prerequisites.ps1,packages.ps1,registry-system.ps1,fonts.ps1,wsl.ps1') "Machine phases: $machine"
    Assert ($user -eq 'packages.ps1,registry-explorer.ps1,registry-taskbar-search.ps1,fonts.ps1,terminal.ps1,powershell-profile.ps1,copilot.ps1,wsl.ps1') "User phases: $user"
    Assert ($null -eq $Script:DevConfigPlanRecord) 'The listing must not leave plan mode on.'
}

Check 'Registry steps take their phase from the hive, a policy, or Scope' {
    $Script:DevConfigPhaseName = 'test'
    Assert ((New-DevConfigRegistryStep -Setting @{ Name = 'A'; KeyPath = 'HKLM\SOFTWARE\X'; ValueName = 'V'; Value = 1; Description = 'a' }).Scope -eq 'Machine') 'HKLM'
    Assert ((New-DevConfigRegistryStep -Setting @{ Name = 'B'; KeyPath = 'HKCU\SOFTWARE\X'; ValueName = 'V'; Value = 1; Description = 'b' }).Scope -eq 'User') 'HKCU'
    Assert ((New-DevConfigRegistryStep -Setting @{ Name = 'C'; KeyPath = 'HKCU\SOFTWARE\X'; ValueName = 'V'; Value = 1; Description = 'c' } -Reset).Scope -eq 'User') 'HKCU reset'
    Assert ((New-DevConfigRegistryStep -Setting @{ Name = 'D'; KeyPath = 'HKCU\SOFTWARE\Policies\X'; ValueName = 'V'; Value = 1; Scope = 'Machine'; Description = 'd' }).Scope -eq 'Machine') 'Scope'
    Assert ((New-DevConfigRegistryStep -Setting @{ Name = 'E'; KeyPath = 'HKLM\SOFTWARE\Policies\X'; ValueName = 'V'; Value = 1; Policy = 'Machine'; Description = 'e' }).Scope -eq 'Machine') 'Policy'
    $failure = $null
    try { $null = New-DevConfigRegistryStep -Setting @{ Name = 'F'; KeyPath = 'HKU\X'; ValueName = 'V'; Value = 1; Description = 'f' } } catch { $failure = $_ }
    Assert $failure 'An unknown hive must name its phase.'
    $Script:DevConfigPhaseName = ''
}

Check 'definitions.json names the phase of step items, package operations, and packages' {
    $entries = @(Get-DevConfigPhasePlan -Phase 'copilot' -Action 'Full')
    $plugin = @($entries | Where-Object { $_.Name -eq 'WinUIPlugin' })[0]
    Assert ((Get-DevConfigPlanEntryScope -Entry $plugin) -eq 'User') 'A step item marked user'
    $entries = @(Get-DevConfigPhasePlan -Phase 'packages' -Action 'Full' -Packages @('Git', 'Python', 'UV', 'nvmForNode'))
    $scopeOf = { param($Name) Get-DevConfigPlanEntryScope -Entry @($entries | Where-Object { $_.Name -eq $Name })[0] }
    Assert ((& $scopeOf 'UV') -eq 'User' -and (& $scopeOf 'PythonRuntime') -eq 'User') 'uv and the Python runtime belong to the user'
    Assert ((& $scopeOf 'Git') -eq 'Machine' -and (& $scopeOf 'NvmPathVariables') -eq 'Machine') 'Packages and operations without a scope are machine-wide'
    $item = @((Get-DevConfigPhaseDefinition -Id 'registry-taskbar-search')['items'] | Where-Object { $_['name'] -eq 'WebSearchOff' })[0]
    $Script:DevConfigPhaseName = 'registry-taskbar-search'
    try {
        Assert ((New-DevConfigRegistryStep -Setting (ConvertTo-DevConfigRegistrySetting -Item $item)).Scope -eq 'Machine') 'WebSearchOff is an HKCU policy the user cannot write'
    } finally {
        $Script:DevConfigPhaseName = ''
    }
}

Check 'Each phase checks and applies only its own steps' {
    $script:ran = [Collections.Generic.List[string]]::new()
    $steps = @(
        New-DevConfigStep -Name 'M' -Scope Machine -Check { $script:mDone } -Apply { $script:ran.Add('M'); $script:mDone = $true }
        New-DevConfigStep -Name 'U' -Scope User -Check { $script:ran.Add('U check'); $script:uDone } -Apply { $script:ran.Add('U'); $script:uDone = $true }
    )
    foreach ($scope in 'Machine', 'User') {
        $Script:DevConfigScope = $scope
        $script:ran.Clear()
        $script:uDone = $false
        $script:mDone = $false
        $Script:DevConfigTally = @{ Done = 0; AlreadyOk = 0; Warned = 0 }
        $Script:DevConfigTalliedSteps = @{}
        $Script:DevConfigWarnedSteps = @()
        $null = Invoke-DevConfigSteps -Steps $steps 6>$null
        if ($scope -eq 'Machine') {
            Assert (($script:ran -join ',') -eq 'M') "Machine ran: $($script:ran -join ',')"
        } else {
            Assert (($script:ran -join ',') -eq 'U check,U,U check') "User ran: $($script:ran -join ',')"
        }
    }
    $Script:DevConfigScope = 'Machine'
    Assert (-not (Test-DevConfigStepsToRun -Steps @($steps[1]))) 'A phase with no machine steps needs no WinGet setup.'
    $Script:DevConfigPhaseTitle = 'Only user steps'
    $Script:DevConfigPhaseHeaderShown = $false
    $output = & { Invoke-DevConfigSteps -Steps @($steps[1]) } 6>&1 | Out-String
    Assert (-not $output.Trim()) "A phase with nothing in this phase must print nothing: $output"
    $Script:DevConfigScope = 'All'
}

Check 'The user phase installs WinGet packages for the user only, with winget.exe' {
    $Script:DevConfigScope = 'User'
    $Script:DevConfigWinGetMode = 'Module'
    Initialize-DevConfigWinGet
    Assert ($Script:DevConfigWinGetMode -eq 'Cli') 'The user phase must not use the all-users WinGet module.'
    $install = (Get-DevConfigWingetInstallArguments -Id 'astral-sh.uv') -join ' '
    Assert ($install -like '*--scope user*--disable-interactivity*') "Install: $install"
    $upgrade = (Get-DevConfigWingetUpgradeArguments -Id 'astral-sh.uv') -join ' '
    Assert ($upgrade -like '*--scope user*--disable-interactivity*') "Upgrade: $upgrade"
    $Script:DevConfigScope = 'Machine'
    $machine = (Get-DevConfigWingetInstallArguments -Id 'Git.Git') -join ' '
    Assert ($machine -notlike '*--scope*' -and $machine -notlike '*--disable-interactivity*') "Machine install: $machine"
    $Script:DevConfigScope = 'All'
    $Script:DevConfigWinGetMode = 'Module'
}

Check 'Setup never runs a per-user tool with administrator rights; only cleanup still does' {
    function Test-DevConfigIsAdmin { $true }
    function Test-DevConfigRunsForSignedInUser { $true }
    function Get-DevConfigSessionId { 1 }
    function Invoke-DevConfigUnelevatedCommand { param($FilePath, $Arguments, $TimeoutSeconds) [pscustomobject]@{ ExitCode = 0; Output = 'task' } }
    $Script:DevConfigAction = 'Partial'
    $failure = $null
    try { $null = Invoke-DevConfigUserTool -Name 'copilot' -Arguments @('plugin', 'list') } catch { $failure = $_ }
    Assert ($failure -and $failure.Exception.Message -like '*user phase*') "Expected a refusal, got: $failure"
    $Script:DevConfigAction = 'Uninstall'
    Assert ((Invoke-DevConfigUserTool -Name 'copilot' -Arguments @('plugin', 'list')).Output -eq 'task') 'Cleanup still uses the per-user task.'
    $Script:DevConfigAction = 'Full'
    Remove-Item function:Test-DevConfigIsAdmin, function:Test-DevConfigRunsForSignedInUser, function:Get-DevConfigSessionId, function:Invoke-DevConfigUnelevatedCommand
    . (Join-Path $stepsDirectory '_elevation.ps1')
}

Check 'Relaunch arguments carry the phase, and leave out the default' {
    $all = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Partial) -join ' '
    Assert ($all -notlike '*-Scope*' -and $all -notlike '*-RunId*') "All: $all"
    $id = 'a' * 32
    $user = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Partial -Scope User -RunId $id -RelayMachineProgress -RequestElevation) -join ' '
    Assert ($user -ceq "-NoProfile -ExecutionPolicy RemoteSigned -File `"C:\Setup\dev-config.ps1`" -Action Partial -Scope User -RunId $id -RelayMachineProgress") "User: $user"
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('devcfg-split-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
try {
    Check 'The hand-off record round-trips, and belongs to one run' {
        $Script:DevConfigWorkload = 'splitfixture'
        $Script:DevConfigAction = 'Partial'
        $Script:DevConfigRunId = 'b' * 32
        $Script:DevConfigTally = @{ Done = 2; AlreadyOk = 5; Warned = 1 }
        $Script:DevConfigWarnedSteps = @('Git')
        $Script:DevConfigRestartPendingSteps = @('WslComponents')
        $Script:DevConfigNotes = @([pscustomobject]@{ Message = 'Sign out'; Warning = $false })
        $Script:DevConfigAfterRestart = $false
        $Script:DevConfigRestartRequestPending = $true
        Save-DevConfigHandoff -Directory $temp -ExitCode 3010 -RestartRequired $true -RestartRecorded $true
        $read = Read-DevConfigHandoff -Directory $temp -RunId ('b' * 32)
        Assert ($read.ExitCode -eq 3010 -and $read.Changed -eq 2 -and $read.AlreadyOk -eq 5) 'Counts'
        Assert (($read.FlaggedSteps -join ',') -eq 'Git' -and ($read.RestartPendingSteps -join ',') -eq 'WslComponents') 'Steps'
        Assert ($read.RestartRequired -and $read.RestartRecorded -and $read.RestartRequestPending -and -not $read.AfterRestart) 'Restart state'
        Assert ($read.Notes[0].Message -eq 'Sign out') 'Notes'
        Assert ($null -eq (Read-DevConfigHandoff -Directory $temp -RunId ('c' * 32))) "Another run's record must not count."
        $path = Get-DevConfigHandoffPath -Directory $temp -RunId ('b' * 32)
        [IO.File]::WriteAllText($path, ([IO.File]::ReadAllText($path) -replace '"restartRequired":\s*true', '"restartRequired": "yes"'))
        $failure = $null
        try { $null = Read-DevConfigHandoff -Directory $temp -RunId ('b' * 32) } catch { $failure = $_ }
        Assert $failure 'A record with the wrong types must be refused.'
    }

    Check "The relay copies this run's machine events, holds back run.end, and starts over with the file" {
        $from = Join-Path $temp 'machine.jsonl'
        $to = Join-Path $temp 'user.jsonl'
        $id = 'd' * 32
        $other = 'e' * 32
        $lines = @(
            "{`"v`":1,`"runId`":`"$other`",`"event`":`"run.start`"}"
            "{`"v`":1,`"runId`":`"$id`",`"event`":`"run.start`"}"
            "{`"v`":1,`"runId`":`"$id`",`"event`":`"phase.start`",`"scope`":`"machine`"}"
            'not json'
            "{`"v`":1,`"runId`":`"$id`",`"event`":`"run.end`",`"exitCode`":0}"
            "{`"v`":1,`"runId`":`"$id`",`"event`":`"step.end`"" # no newline yet: still being written
        )
        [IO.File]::WriteAllText($from, ($lines -join "`n"))
        $result = Copy-DevConfigMachineProgress -From $from -To $to -RunId $id
        $copied = @([IO.File]::ReadAllLines($to))
        Assert ($copied.Count -eq 2 -and $copied[0] -like '*run.start*' -and $copied[1] -like '*phase.start*') "Copied: $($copied -join ' | ')"
        Assert ($result.RunEnd -like '*run.end*' -and $result.Count -eq 3) "Result: $($result.Count) $($result.RunEnd)"
        Assert ((Copy-DevConfigMachineProgress -From $from -RunId $id).Count -eq 3) 'Counting must match.'
        $again = Copy-DevConfigMachineProgress -From $from -To $to -RunId $id -Skip 3 -Append
        Assert (@([IO.File]::ReadAllLines($to)).Count -eq 2 -and $again.Count -eq 3) 'Skipped events must not be copied twice.'
    }

    Check 'The relay follows a live machine phase until it exits' {
        $from = Join-Path $temp 'live.jsonl'
        $to = Join-Path $temp 'live-user.jsonl'
        $id = 'f' * 32
        [IO.File]::WriteAllText($from, "{`"v`":1,`"runId`":`"old`",`"event`":`"run.start`"}`n")
        $writer = @"
`$path = '$from'
Start-Sleep -Milliseconds 600
[IO.File]::WriteAllText(`$path, '')
foreach (`$e in 'run.start', 'phase.start', 'step.end', 'run.end') {
    `$s = [IO.FileStream]::new(`$path, 'Append', 'Write', 'ReadWrite, Delete')
    `$b = [Text.Encoding]::UTF8.GetBytes('{"v":1,"runId":"$id","event":"' + `$e + '"}' + [char]10)
    `$s.Write(`$b, 0, `$b.Length); `$s.Dispose()
    Start-Sleep -Milliseconds 300
}
"@
        $shell = (Get-Process -Id $PID).Path
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($writer))
        $proc = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded -PassThru -WindowStyle Hidden
        $null = $proc.Handle
        $result = Copy-DevConfigMachineProgress -Process $proc -From $from -To $to -RunId $id
        $events = @([IO.File]::ReadAllLines($to) | ForEach-Object { ($_ | ConvertFrom-Json).event }) -join ','
        Assert ($events -eq 'run.start,phase.start,step.end') "Relayed: $events"
        Assert ($result.RunEnd -like '*run.end*') 'run.end must come back to the caller.'
    }

    Check "bootstrap.ps1 carries the same relay as steps\_phases.ps1" {
        $normalize = { param($Text) (($Text -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join "`n" }
        $phasesAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $stepsDirectory '_phases.ps1'), [ref]$null, [ref]$null)
        $bootstrapAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
        $find = { param($Ast) @($Ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Copy-DevConfigMachineProgress' }, $true)) }
        $a = @(& $find $phasesAst)
        $b = @(& $find $bootstrapAst)
        Assert ($a.Count -eq 1 -and $b.Count -eq 1) 'Each file defines the relay once.'
        Assert ((& $normalize $a[0].Extent.Text) -ceq (& $normalize $b[0].Extent.Text)) 'The two copies differ.'
    }

    # A real split run: a copy of the setup tree with a fixture workload, where only a process started with
    # -Scope Machine counts as elevated and the UAC prompt is a plain start.
    $root = Join-Path $temp 'windows-dev-config'
    Copy-Item -LiteralPath $sourceRoot -Destination $root -Recurse
    $record = Join-Path $temp 'record.txt'
    $elevationPath = Join-Path $root 'steps\_elevation.ps1'
    $elevation = [IO.File]::ReadAllText($elevationPath)
    $elevation = $elevation.Replace('function Test-DevConfigIsAdmin {', "function Test-DevConfigIsAdmin {`n    return ([Environment]::GetCommandLineArgs() -join ' ') -match '-Scope Machine'")
    # Only administrators can create the elevated run's temp folder; a plain folder stands in for it.
    $elevation = $elevation.Replace('function New-DevConfigAdminOnlyFolder {', 'function New-DevConfigAdminOnlyFolderUnused {') +
        "`nfunction New-DevConfigAdminOnlyFolder {`n    param([string] `$Prefix, `$TraverseUser)`n    return [IO.Directory]::CreateDirectory([IO.Path]::Combine([IO.Path]::GetTempPath(), `$Prefix + [guid]::NewGuid().ToString('N'))).FullName`n}`n"
    [IO.File]::WriteAllText($elevationPath, $elevation)
    # The temp folder isn't admin-only, which would turn the machine phase's progress off.
    $securityPath = Join-Path $root 'steps\_security.ps1'
    [IO.File]::WriteAllText($securityPath, [IO.File]::ReadAllText($securityPath).Replace('function Assert-DevConfigProtectedTree {', "function Assert-DevConfigProtectedTree {`n    return"))
    $phasesPath = Join-Path $root 'steps\_phases.ps1'
    [IO.File]::WriteAllText($phasesPath, [IO.File]::ReadAllText($phasesPath).Replace('-ArgumentList $Arguments -Verb RunAs -PassThru', '-ArgumentList $Arguments -PassThru -WindowStyle Hidden'))
    # Each fixture phase is steps\<id>.ps1 with Invoke-<Id>Phase, as for the real phases. Its operations declare no
    # scope in code: the copy's definitions.json marks the user steps, as it does for the real phases.
    $writeFixture = @"
function Write-SplitFixture([string] `$Name) {
    `$scope = if (([Environment]::GetCommandLineArgs() -join ' ') -match '-Scope Machine') { 'machine-process' } else { 'user-process' }
    Add-Content -LiteralPath '$record' -Value "`$Name|`$scope|`$(`$Script:DevConfigScope)|restart=`$(`$Script:DevConfigRestartRequired)"
}
# When a test holds the user's progress file, the machine phase waits here until it's let go, so the user phase never
# starts while it's held.
function Wait-SplitFixtureRelease {
    if (-not (Test-Path -LiteralPath '$record.hold')) { return }
    `$deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath '$record.released') -and [DateTime]::UtcNow -lt `$deadline) { Start-Sleep -Milliseconds 50 }
}
"@
    [IO.File]::WriteAllText((Join-Path $root 'steps\split-both.ps1'), $writeFixture + @"
function Invoke-SplitBothPhase {
    Invoke-DevConfigSteps -Steps @(
        New-DevConfigOperation -Name 'MachineOne' -Install (New-DevConfigStep -Name 'MachineOne' -Check { `$false } -Apply { Write-SplitFixture 'MachineOne'; Wait-SplitFixtureRelease; Set-DevConfigStepRestartPending -Reason 'fixture' })
        New-DevConfigOperation -Name 'UserOne' -Install (New-DevConfigStep -Name 'UserOne' -Check { Test-Path -LiteralPath '$record.UserOne' } -Apply { Write-SplitFixture 'UserOne'; Set-Content -LiteralPath '$record.UserOne' -Value 1 })
    )
}
"@)
    [IO.File]::WriteAllText((Join-Path $root 'steps\split-machine.ps1'), $writeFixture + @"
function Invoke-SplitMachinePhase {
    Invoke-DevConfigSteps -Steps @(New-DevConfigOperation -Name 'MachineTwo' -Install (New-DevConfigStep -Name 'MachineTwo' -Check { Test-Path -LiteralPath '$record.MachineTwo' } -Apply { Write-SplitFixture 'MachineTwo'; Set-Content -LiteralPath '$record.MachineTwo' -Value 1 }))
}
"@)
    [IO.File]::WriteAllText((Join-Path $root 'steps\split-user.ps1'), $writeFixture + @"
function Invoke-SplitUserPhase {
    Invoke-DevConfigSteps -Steps @(New-DevConfigOperation -Name 'UserTwo' -Install (New-DevConfigStep -Name 'UserTwo' -Check { `$false } -Apply { Write-SplitFixture 'UserTwo'; throw 'fixture flag' }))
}
"@)
    $fixtureItem = { param($Name, $Scope, [switch] $BestEffort)
        $item = [ordered]@{ name = $Name; kind = 'step'; description = $Name; actions = @('Full', 'Partial') }
        if ($Scope) { $item.scope = $Scope }
        if ($BestEffort) { $item.bestEffort = $true }
        [pscustomobject]$item
    }
    $definitionsCopy = Join-Path $root 'definitions.json'
    $definitions = [IO.File]::ReadAllText($definitionsCopy) | ConvertFrom-Json
    $definitions.phases += [pscustomobject]@{ id = 'split-both'; items = @((& $fixtureItem 'MachineOne'), (& $fixtureItem 'UserOne' 'user')) }
    $definitions.phases += [pscustomobject]@{ id = 'split-machine'; items = @(& $fixtureItem 'MachineTwo' 'machine') }
    $definitions.phases += [pscustomobject]@{ id = 'split-user'; items = @(& $fixtureItem 'UserTwo' 'user' -BestEffort) }
    $definitions.workloads += [pscustomobject]@{ id = 'splitfixture'; kind = 'devconfig'; name = 'Split fixture'; actions = @('Full', 'Partial'); phases = @(
            [pscustomobject]@{ phase = 'split-both'; title = 'Both' }
            [pscustomobject]@{ phase = 'split-user'; title = 'User only' }
            [pscustomobject]@{ phase = 'split-machine'; title = 'Machine only' }) }
    $definitions.workloads += [pscustomobject]@{ id = 'splitmachine'; kind = 'devconfig'; name = 'Machine only'; actions = @('Full'); phases = @(
            [pscustomobject]@{ phase = 'split-machine'; title = 'Machine only' }) }
    [IO.File]::WriteAllText($definitionsCopy, ($definitions | ConvertTo-Json -Depth 32))
    $pinCopy = Join-Path $root 'steps\_definitions.ps1'
    $digest = Get-DevConfigCanonicalSha256 -Bytes ([IO.File]::ReadAllBytes($definitionsCopy))
    [IO.File]::WriteAllText($pinCopy, ([IO.File]::ReadAllText($pinCopy) -replace "DevConfigDefinitionsSha256 = '[0-9a-f]{64}'", "DevConfigDefinitionsSha256 = '$digest'"))
    $userProgress = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CalmOS\splitfixture-progress.jsonl'
    $userLog = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CalmOS\splitfixture-log.txt'
    foreach ($leftover in $userProgress, $userLog, (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CalmOS\splitfixture-tally.json')) {
        Remove-Item -LiteralPath $leftover -Force -ErrorAction SilentlyContinue
    }

    Check 'An unelevated run drives the machine phase, then runs the user phase itself and ends the run once' {
        $shell = (Get-Process -Id $PID).Path
        $empty = Join-Path $temp 'stdin.txt'
        [IO.File]::WriteAllText($empty, '')
        $output = Join-Path $temp 'driver.txt'
        $proc = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $root 'dev-config.ps1')`"",
            '-Workload', 'splitfixture', '-Action', 'Full', '-AllowUnsigned', '-Progress', '-NoWait', '-NoRestart' `
            -RedirectStandardInput $empty -RedirectStandardOutput $output -Wait -PassThru -WindowStyle Hidden
        $console = [IO.File]::ReadAllText($output)
        Assert ($proc.ExitCode -eq 3010) "Exit code $($proc.ExitCode). Output:`n$console"
        $ran = @(Get-Content -LiteralPath $record)
        Assert (($ran -join ';') -eq 'MachineOne|machine-process|Machine|restart=False;MachineTwo|machine-process|Machine|restart=True;UserOne|user-process|User|restart=True;UserTwo|user-process|User|restart=True') "Ran: $($ran -join '; ')"
        $events = @(Get-Content -LiteralPath $userProgress | ForEach-Object { $_ | ConvertFrom-Json })
        $runIds = @($events | ForEach-Object { $_.runId } | Select-Object -Unique)
        Assert ($runIds.Count -eq 1) "Run ids: $($runIds -join ', ')"
        $names = ($events | ForEach-Object { $_.event }) -join ','
        Assert (@($events | Where-Object { $_.event -eq 'run.start' }).Count -eq 1 -and @($events | Where-Object { $_.event -eq 'run.end' }).Count -eq 1 -and
            $events[0].event -eq 'run.start' -and $events[-1].event -eq 'run.end') "Events: $names"
        Assert ($events[0].phaseCount -eq 4) "phaseCount: $($events[0].phaseCount)"
        $phaseStarts = @($events | Where-Object { $_.event -eq 'phase.start' } | ForEach-Object { "$($_.index)/$($_.count) $($_.id) $($_.scope) $($_.title)" }) -join '; '
        Assert ($phaseStarts -eq '1/4 split-both machine Both; 2/4 split-machine machine Machine only; 3/4 split-both user Both; 4/4 split-user user User only') "Phases: $phaseStarts"
        $end = $events[-1]
        Assert ($end.status -eq 'completed' -and $end.exitCode -eq 3010 -and $end.changed -eq 2 -and $end.flagged -eq 1 -and $end.restartRequired) "run.end: $($end | ConvertTo-Json -Compress)"
        Assert ($console -match '2 changed, 0 already up to date, 1 flagged, 1 waiting for a restart') "Summary missing:`n$console"
        Assert (Test-Path -LiteralPath $userLog) 'The user phase keeps its log in the user folder.'
        Assert (Test-Path -LiteralPath (Join-Path $root 'splitfixture-log.txt')) 'The machine phase keeps its log in the install folder.'
    }

    Check 'A workload with no user steps still ends the run in the user phase' {
        $machineProgress = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'CalmOS\splitmachine-progress.jsonl'
        try {
            $shell = (Get-Process -Id $PID).Path
            $empty = Join-Path $temp 'stdin.txt'
            $output = Join-Path $temp 'driver-machine.txt'
            $proc = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $root 'dev-config.ps1')`"",
                '-Workload', 'splitmachine', '-Action', 'Full', '-AllowUnsigned', '-Progress', '-NoWait', '-NoRestart' `
                -RedirectStandardInput $empty -RedirectStandardOutput $output -Wait -PassThru -WindowStyle Hidden
            $console = [IO.File]::ReadAllText($output)
            Assert ($proc.ExitCode -eq 0) "Exit code $($proc.ExitCode). Output:`n$console"
            $events = @(Get-Content -LiteralPath $machineProgress | ForEach-Object { ($_ | ConvertFrom-Json).event })
            Assert ($events[0] -eq 'run.start' -and $events[-1] -eq 'run.end' -and @($events | Where-Object { $_ -eq 'run.end' }).Count -eq 1) "Events: $($events -join ',')"
        } finally {
            foreach ($leftover in 'splitmachine-progress.jsonl', 'splitmachine-log.txt') {
                Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "CalmOS\$leftover") -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Check "A progress file the relay couldn't open, still holding an earlier run, is started over, not appended to" {
        $old = 'e' * 32
        [IO.File]::WriteAllText($userProgress, "{`"v`":1,`"runId`":`"$old`",`"event`":`"run.start`"}`n{`"v`":1,`"runId`":`"$old`",`"event`":`"run.end`"}`n")
        # Another program holds the earlier file without sharing writes while the driver starts, so the relay drops the
        # machine phase's events. The machine phase's first step waits until it lets go. The relay starts its five
        # attempts to open the file (about 0.75 s) as it starts the machine phase, so they are over 2 s after that step
        # runs. Only then is the file released, and the user phase starts after that.
        Remove-Item -LiteralPath $record, "$record.released" -ErrorAction SilentlyContinue
        [IO.File]::WriteAllText("$record.hold", '')
        $ready = Join-Path $temp 'holder.ready'
        $holder = "`$s = [IO.FileStream]::new('$userProgress', 'Open', 'Read', 'Read'); [IO.File]::WriteAllText('$ready', ''); " +
            "`$deadline = [DateTime]::UtcNow.AddSeconds(120); while (-not (Test-Path -LiteralPath '$record') -and [DateTime]::UtcNow -lt `$deadline) { Start-Sleep -Milliseconds 50 }; " +
            "Start-Sleep -Seconds 2; `$s.Dispose(); [IO.File]::WriteAllText('$record.released', '')"
        $shell = (Get-Process -Id $PID).Path
        $holderProcess = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand',
            ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($holder))) -PassThru -WindowStyle Hidden
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
        Assert (Test-Path -LiteralPath $ready) 'The holder never opened the file.'
        $empty = Join-Path $temp 'stdin.txt'
        $output = Join-Path $temp 'driver-locked.txt'
        $proc = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $root 'dev-config.ps1')`"",
            '-Workload', 'splitfixture', '-Action', 'Full', '-AllowUnsigned', '-Progress', '-NoWait', '-NoRestart' `
            -RedirectStandardInput $empty -RedirectStandardOutput $output -Wait -PassThru -WindowStyle Hidden
        $holderProcess.WaitForExit()
        Remove-Item -LiteralPath "$record.hold", "$record.released" -ErrorAction SilentlyContinue
        $console = [IO.File]::ReadAllText($output)
        Assert ($proc.ExitCode -eq 3010) "Exit code $($proc.ExitCode). Output:`n$console"
        $events = @(Get-Content -LiteralPath $userProgress | ForEach-Object { $_ | ConvertFrom-Json })
        $runIds = @($events | ForEach-Object { $_.runId } | Select-Object -Unique)
        Assert ($runIds.Count -eq 1 -and $runIds[0] -ne $old) "Run ids: $($runIds -join ', ')"
        $names = ($events | ForEach-Object { $_.event }) -join ','
        Assert ($events[0].event -eq 'run.start' -and $events[-1].event -eq 'run.end' -and
            @($events | Where-Object { $_.event -eq 'run.end' }).Count -eq 1) "Events: $names"
        # What a consumer sees: the file starts over with the user phase, so the machine phase's events aren't in it.
        $machineStarts = @($events | Where-Object { $_.event -eq 'phase.start' -and $_.PSObject.Properties['scope'] -and $_.scope -eq 'machine' })
        Assert ($machineStarts.Count -eq 0 -and @($events | Where-Object { $_.event -eq 'phase.start' }).Count -gt 0) "The relay wasn't locked out: $names"
    }

    Check 'A failed machine phase stops the run before the user phase' {
        Remove-Item -LiteralPath $record, "$record.UserOne", "$record.MachineTwo" -ErrorAction SilentlyContinue
        $fixture = Join-Path $root 'steps\split-machine.ps1'
        [IO.File]::WriteAllText($fixture, [IO.File]::ReadAllText($fixture).Replace("-Check { Test-Path -LiteralPath '$record.MachineTwo' } -Apply { Write-SplitFixture 'MachineTwo'; Set-Content -LiteralPath '$record.MachineTwo' -Value 1 }", "-Check { `$false } -Apply { throw 'machine broke' }"))
        $shell = (Get-Process -Id $PID).Path
        $empty = Join-Path $temp 'stdin.txt'
        $output = Join-Path $temp 'driver-fail.txt'
        $proc = Start-Process -FilePath $shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $root 'dev-config.ps1')`"",
            '-Workload', 'splitfixture', '-Action', 'Full', '-AllowUnsigned', '-Progress', '-NoWait', '-NoRestart' `
            -RedirectStandardInput $empty -RedirectStandardOutput $output -Wait -PassThru -WindowStyle Hidden
        $console = [IO.File]::ReadAllText($output)
        Assert ($proc.ExitCode -eq 1) "Exit code $($proc.ExitCode). Output:`n$console"
        $ran = @(Get-Content -LiteralPath $record -ErrorAction SilentlyContinue)
        Assert (@($ran | Where-Object { $_ -like 'User*' }).Count -eq 0) "The user phase ran: $($ran -join '; ')"
        Assert ($console -match 'stopped in the machine phase' -and $console -match 'machine broke') "Output:`n$console"
        $events = @(Get-Content -LiteralPath $userProgress | ForEach-Object { $_ | ConvertFrom-Json })
        Assert ($events[-1].event -eq 'run.end' -and $events[-1].status -eq 'failed') "Last event: $($events[-1] | ConvertTo-Json -Compress)"
    }

    Check 'The user phase refuses administrator rights when the same account also runs without them' {
        function Test-DevConfigIsAdmin { $true }
        function Test-DevConfigRunsForSignedInUser { $true }
        $failure = $null
        try { Assert-DevConfigUserPhaseAccount } catch { $failure = $_ }
        Assert ($failure -and $failure.Exception.Message -like '*not elevated*') "Expected a refusal: $failure"
        function Test-DevConfigRunsForSignedInUser { $false }
        Assert-DevConfigUserPhaseAccount
        Remove-Item function:Test-DevConfigIsAdmin, function:Test-DevConfigRunsForSignedInUser
        . (Join-Path $stepsDirectory '_elevation.ps1')
    }
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($leftover in 'splitfixture-progress.jsonl', 'splitfixture-log.txt', 'splitfixture-tally.json') {
        Remove-Item -LiteralPath (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "CalmOS\$leftover") -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
