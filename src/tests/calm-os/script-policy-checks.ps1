# Checks that the processes setup starts with no policy of their own (the user phase's task and the resume task after a
# restart) still run the unsigned scripts under Windows' default policy, without PowerShell 7 and without changing the
# machine: the policy is simulated for each child with PSExecutionPolicyPreference, the process scope Windows PowerShell
# reads, and nothing is registered.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\windows-dev-config')).Path
foreach ($helper in @('_console', '_elevation', '_reboot-resume', '_phases')) {
    . (Join-Path $sourceRoot "steps\$helper.ps1")
}

$script:passed = 0
$script:failed = 0
function Assert-Check([bool] $Condition, [string] $Label) {
    if ($Condition) {
        Write-Host "PASS  $Label" -ForegroundColor Green
        $script:passed++
    } else {
        Write-Host "FAIL  $Label" -ForegroundColor Red
        $script:failed++
    }
}

$windowsPowerShell = [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe')
$work = Join-Path $env:TEMP ('script-policy-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null

# No PowerShell 7 in Program Files: the tasks fall back to Windows PowerShell.
$emptyRoot = New-Item -ItemType Directory -Path (Join-Path $work 'ProgramFiles')
function Get-DevConfigProgramFilesRoots { $emptyRoot.FullName }

# An unsigned stand-in for dev-config.ps1 that only proves it ran.
$setup = Join-Path $work 'dev-config.ps1'
[IO.File]::WriteAllText($setup, "exit 42`r`n", [Text.UTF8Encoding]::new($false))

# Runs the command line a task would, under a simulated policy that the child inherits unless its arguments name another.
function Invoke-AsTask([string] $Shell, [string] $Arguments, [string] $Policy) {
    # Only ever the stand-in, so a wrong command line can't start a real setup here.
    if ($Shell -ne $windowsPowerShell -or $Arguments -notmatch ('^-NoProfile (-ExecutionPolicy RemoteSigned )?-File "' + [regex]::Escape($setup) + '" ')) { throw "Not the stand-in script: $Shell $Arguments" }
    $saved = $env:PSExecutionPolicyPreference
    try {
        $env:PSExecutionPolicyPreference = $Policy
        $start = [Diagnostics.ProcessStartInfo]::new($Shell, $Arguments)
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        [pscustomobject]@{ ExitCode = $process.ExitCode; Text = $output.Result + $errors }
    } finally {
        $env:PSExecutionPolicyPreference = $saved
    }
}

try {
    # The user phase: an elevated run hands it to a task as the signed-in user.
    function Get-DevConfigSessionId { 1 }
    $script:task = $null
    function New-ScheduledTaskAction { param($Execute, $Argument) $script:task = [pscustomobject]@{ Execute = $Execute; Argument = $Argument }; throw 'stop before registering' }
    function Register-ScheduledTask { throw 'Checks must not register tasks.' }
    $userArguments = Get-DevConfigRelaunchArguments -ScriptPath $setup -AllowUnsigned -Progress -NoWait -RequestElevation -Action Full -Workload go `
        -NoRestart -Scope User -RunId ('0' * 32) -RelayMachineProgress
    try { $null = Invoke-DevConfigUserPhaseTask -Arguments $userArguments 6>$null } catch { Write-Verbose $_.Exception.Message }
    $userTask = $script:task
    Assert-Check ($userTask -and $userTask.Execute -eq $windowsPowerShell) "Without PowerShell 7 the user phase's task runs Windows PowerShell: $($userTask.Execute)"
    Assert-Check ($userTask.Argument -clike '-NoProfile -ExecutionPolicy RemoteSigned -File *-AllowUnsigned*') "The user phase's task names RemoteSigned: $($userTask.Argument)"

    # The resume task after a restart.
    $script:task = $null
    function Invoke-DevConfigNativeCommand { throw 'Checks must not restart Windows.' }
    $Script:DevConfigAllowUnsigned = $true
    $Script:DevConfigProgress = $true
    $Script:DevConfigNoWait = $false
    $Script:DevConfigAction = 'Full'
    $Script:DevConfigWorkload = 'go'
    $Script:DevConfigSkip = @()
    try { $null = Suspend-DevConfigForReboot -ScriptPath $setup 6>$null } catch { Write-Verbose $_.Exception.Message }
    $resumeTask = $script:task
    Assert-Check ($resumeTask -and $resumeTask.Execute -eq $windowsPowerShell) "Without PowerShell 7 the resume task runs Windows PowerShell: $($resumeTask.Execute)"
    Assert-Check ($resumeTask.Argument -clike '-NoProfile -ExecutionPolicy RemoteSigned -File *-Resumed*-AllowUnsigned*') "The resume task names RemoteSigned: $($resumeTask.Argument)"

    # Run both for real. Restricted is Windows' default; AllSigned is what a user may have set. Group Policy isn't simulated:
    # it overrides any process policy.
    foreach ($case in @(@{ Name = "the user phase's task"; Task = $userTask }, @{ Name = 'the resume task'; Task = $resumeTask })) {
        foreach ($policy in @('Restricted', 'AllSigned')) {
            $run = Invoke-AsTask $case.Task.Execute $case.Task.Argument $policy
            Assert-Check ($run.ExitCode -eq 42) "Under $policy, $($case.Name) runs the unsigned script (exit code $($run.ExitCode)) $($run.Text.Trim())"
        }
        # The control: without the policy it names, the same command is refused, as it was before. The error id isn't translated.
        $bare = $case.Task.Argument.Replace('-ExecutionPolicy RemoteSigned ', '')
        $run = Invoke-AsTask $case.Task.Execute $bare 'Restricted'
        Assert-Check ($run.ExitCode -ne 42 -and $run.Text -match 'UnauthorizedAccess') "Without it, Restricted refuses $($case.Name) (exit code $($run.ExitCode))"
    }

    # RemoteSigned refuses a script still marked as downloaded, so every script setup installs is unblocked first.
    Set-Content -LiteralPath $setup -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3"
    $run = Invoke-AsTask $userTask.Execute $userTask.Argument 'Restricted'
    Assert-Check ($run.ExitCode -ne 42) "A script marked as downloaded doesn't run under RemoteSigned (exit code $($run.ExitCode))"
    Unblock-File -LiteralPath $setup
    $run = Invoke-AsTask $userTask.Execute $userTask.Argument 'Restricted'
    Assert-Check ($run.ExitCode -eq 42) "Unblocked, it runs (exit code $($run.ExitCode))"
    $bootstrapText = [IO.File]::ReadAllText((Join-Path $sourceRoot 'bootstrap.ps1'))
    Assert-Check ($bootstrapText.Contains("Get-ChildItem -LiteralPath `$InstallRoot -Recurse -Filter '*.ps1' -File | Unblock-File") -and
        $bootstrapText.Contains("Get-ChildItem -LiteralPath `$scenarioRoot -Recurse -Filter '*.ps1' -File | Unblock-File")) 'Bootstrap unblocks the scripts it installs and the scenarios it stages'
    $unblock = $bootstrapText.IndexOf("Get-ChildItem -LiteralPath `$workloadsDir -Recurse -Filter '*.ps1' -File | Unblock-File")
    Assert-Check ($unblock -ge 0 -and $unblock -lt $bootstrapText.IndexOf(". (Join-Path `$workloadsDir '_common\content-hashes.ps1')")) 'Bootstrap unblocks a scenario''s helper before loading it'

    # Bootstrap's own launches (dev-config.ps1, the user phase, the installed bootstrap and the AI scenarios) name it too.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
    $starts = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Right.Extent.Text -like "@('-NoProfile'*"
    }, $true))
    $bare = @($starts | Where-Object { $_.Right.Extent.Text -ne "@('-NoProfile', '-ExecutionPolicy', 'RemoteSigned')" })
    Assert-Check ($starts.Count -eq 4 -and $bare.Count -eq 0) "Every shell bootstrap starts names RemoteSigned ($($starts.Count) launches; without it: $(($bare | ForEach-Object { $_.Extent.StartLineNumber }) -join ', '))"
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed -gt 0) { exit 1 }
exit 0
