# Checks that a per-user uv counts and is upgraded as the user, without running winget.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$stepsDirectory = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
. (Join-Path $stepsDirectory '_environment.ps1')
. (Join-Path $stepsDirectory '_winget.ps1')
. (Join-Path $stepsDirectory 'packages.ps1')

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

$script:calls = [Collections.Generic.List[string]]::new()
$script:userState = 'Absent'
$script:upgradeFixes = $true
$script:unverified = $null
$script:forSignedInUser = $true
$script:removeAfterFirstQuery = $false
function Test-DevConfigIsAdmin { $true }
function Test-DevConfigRunsForSignedInUser { $script:forSignedInUser }
$script:cliUsable = $true
$Script:DevConfigWinGetMode = 'Module'
function Test-DevConfigWingetCliUsable { $script:cliUsable }
function Invoke-DevConfigWingetSourceOperation { param($Name, $ScriptBlock, [switch] $RetryPackageFailure) & $ScriptBlock }
function Invoke-DevConfigWingetCli {
    param($Arguments)
    $script:calls.Add("cli $($Arguments -join ' ')")
    if ($script:userState -eq 'Absent') { return [pscustomobject]@{ ExitCode = $Script:DevConfigWingetNotFound; Output = '' } }
    if ($script:removeAfterFirstQuery) { $script:userState = 'Absent' }
    # winget list --upgrade-available reports no match when nothing has an upgrade.
    $output = if ($Arguments -contains '--upgrade-available' -and $script:userState -eq 'UpgradeAvailable') {
        "Name Id Version Available`r`nuv   astral-sh.uv 0.9.0 0.13.15`r`n"
    } elseif ($Arguments -contains '--upgrade-available') {
        return [pscustomobject]@{ ExitCode = $Script:DevConfigWingetNotFound; Output = '' }
    } else {
        "Name Id Version`r`nuv   astral-sh.uv 0.13.15`r`n"
    }
    [pscustomobject]@{ ExitCode = 0; Output = $output }
}
# The real helper runs with the signed-in user's limited token; the account gate is tested separately.
function Invoke-DevConfigUserTool {
    param($Name, $Arguments, $TimeoutSeconds)
    $script:calls.Add("$Name $($Arguments -join ' ') (as user)")
    if ($script:upgradeFixes) { $script:userState = 'Current' }
    [pscustomobject]@{ ExitCode = $script:upgradeExitCode; Output = '' }
}
$script:upgradeExitCode = 0
# WinGet setup is outside this test.
function Test-DevConfigStepsToRun { param($Steps) $false }
function Test-DevConfigWingetPackageInstalled { param($Id, [switch] $AnyVersion) $script:calls.Add("machine check $Id"); $false }
function Install-DevConfigWingetPackage { param($Id) $script:calls.Add("machine install $Id") }
function Wait-DevConfigWingetPackageSettled { param($Id, [switch] $AnyVersion) }
function Set-DevConfigStepUnverified { param($Reason) $script:unverified = $Reason }
function Start-Sleep { param($Seconds, $Milliseconds) }
function New-DevConfigStep {
    param($Name, $Description, [switch] $BestEffort, $SkipIds, $Check, $Apply, $ArgumentList)
    [pscustomobject]@{ Name = $Name; Check = $Check; Apply = $Apply; ArgumentList = $ArgumentList }
}
function Invoke-DevConfigSteps { param($Steps) $script:steps = $Steps }

$Script:DevConfigAction = 'Partial'
function Get-Step([string] $Name) {
    Invoke-PackagesPhase -Packages @($Name)
    @($script:steps | Where-Object { $_.Name -eq $Name })[0]
}
function Invoke-Check($Step) { $a = $Step.ArgumentList; & $Step.Check @a }
function Invoke-Apply($Step) { $a = $Step.ArgumentList; & $Step.Apply @a }

Check 'Only UV is marked UserScopeOk' {
    $marked = @(Get-DevConfigPackageCatalog | Where-Object { $_['UserScopeOk'] } | ForEach-Object { $_.Name })
    Assert ($marked.Count -eq 1 -and $marked[0] -eq 'UV') "Marked: $($marked -join ', ')"
}

Check 'A current per-user uv counts as done and nothing machine-wide is checked' {
    $script:calls.Clear(); $script:userState = 'Current'
    $step = Get-Step 'UV'
    Assert (Invoke-Check $step) 'A current per-user copy must count as done.'
    Assert (@($script:calls | Where-Object { $_ -like 'machine*' }).Count -eq 0) "Unexpected machine call: $($script:calls -join '; ')"
    Assert ($script:calls[0] -eq 'cli list --id astral-sh.uv --exact --source winget --scope user --accept-source-agreements') "Unexpected query: $($script:calls[0])"
}

Check 'An outdated per-user uv is upgraded as the user, never installed machine-wide' {
    $script:calls.Clear(); $script:userState = 'UpgradeAvailable'; $script:unverified = $null
$script:forSignedInUser = $true
$script:removeAfterFirstQuery = $false
function Test-DevConfigIsAdmin { $true }
function Test-DevConfigRunsForSignedInUser { $script:forSignedInUser }
$script:cliUsable = $true
$Script:DevConfigWinGetMode = 'Module'
function Test-DevConfigWingetCliUsable { $script:cliUsable }
    $step = Get-Step 'UV'
    Assert (-not (Invoke-Check $step)) 'An outdated per-user copy must not count as done.'
    Invoke-Apply $step
    $upgrade = @($script:calls | Where-Object { $_ -like 'winget.exe upgrade*' })
    Assert ($upgrade.Count -eq 1 -and $upgrade[0] -like '*--id astral-sh.uv --exact --source winget --scope user*(as user)') "Unexpected upgrade: $($script:calls -join '; ')"
    Assert (@($script:calls | Where-Object { $_ -like 'machine*' }).Count -eq 0) "Unexpected machine call: $($script:calls -join '; ')"
    Assert ($null -eq $script:unverified) "Unexpectedly unverified: $script:unverified"
}

Check 'An upgrade the catalog never confirms is reported as unverified' {
    $script:userState = 'UpgradeAvailable'; $script:upgradeFixes = $false; $script:unverified = $null
$script:forSignedInUser = $true
$script:removeAfterFirstQuery = $false
function Test-DevConfigIsAdmin { $true }
function Test-DevConfigRunsForSignedInUser { $script:forSignedInUser }
$script:cliUsable = $true
$Script:DevConfigWinGetMode = 'Module'
function Test-DevConfigWingetCliUsable { $script:cliUsable }
    Invoke-Apply (Get-Step 'UV')
    Assert ($script:unverified -like '*per-user astral-sh.uv*') "Expected an unverified note: $script:unverified"
    $script:upgradeFixes = $true
}

Check 'Without a per-user uv the machine-wide install runs as before' {
    $script:calls.Clear(); $script:userState = 'Absent'
    $step = Get-Step 'UV'
    Assert (-not (Invoke-Check $step)) 'A missing uv must not count as done.'
    Assert ($script:calls -contains 'machine check astral-sh.uv') 'The machine-wide check must run.'
    Invoke-Apply $step
    Assert ($script:calls -contains 'machine install astral-sh.uv') "Expected a machine install: $($script:calls -join '; ')"
    Assert (@($script:calls | Where-Object { $_ -like 'winget.exe upgrade*' }).Count -eq 0) 'No per-user upgrade may run.'
}

Check 'A per-user copy that appears after the check is upgraded, not installed over' {
    $script:calls.Clear(); $script:userState = 'Absent'
    $step = Get-Step 'UV'
    $null = Invoke-Check $step
    $script:userState = 'UpgradeAvailable'
    Invoke-Apply $step
    Assert (@($script:calls | Where-Object { $_ -eq 'machine install astral-sh.uv' }).Count -eq 0) 'The machine install must not run over a per-user copy.'
    Assert (@($script:calls | Where-Object { $_ -like 'winget.exe upgrade --id astral-sh.uv*--scope user*(as user)' }).Count -eq 1) "Expected one per-user upgrade: $($script:calls -join '; ')"
}

Check 'A per-user uv removed between the two queries counts as absent' {
    $script:calls.Clear(); $script:userState = 'Current'; $script:removeAfterFirstQuery = $true
    $state = Get-DevConfigWingetUserScopeState -Id 'astral-sh.uv'
    $script:removeAfterFirstQuery = $false
    Assert ($state -eq 'Absent') "Expected Absent, got $state"
}

Check "Another account's registrations are ignored when setup can't run as the signed-in user" {
    $script:calls.Clear(); $script:userState = 'UpgradeAvailable'; $script:forSignedInUser = $false
    $step = Get-Step 'UV'
    $null = Invoke-Check $step
    Invoke-Apply $step
    $script:forSignedInUser = $true
    Assert (@($script:calls | Where-Object { $_ -like '*--scope user*' }).Count -eq 0) "Unexpected per-user call: $($script:calls -join '; ')"
    Assert ($script:calls -contains 'machine install astral-sh.uv') 'The machine-wide install must run instead.'
}

Check "Without a usable winget.exe the machine-wide path runs as before" {
    $script:calls.Clear(); $script:userState = 'Current'; $script:cliUsable = $false
    $step = Get-Step 'UV'
    $null = Invoke-Check $step
    $script:cliUsable = $true
    Assert (@($script:calls | Where-Object { $_ -like 'cli *' }).Count -eq 0) "Unexpected winget.exe call: $($script:calls -join '; ')"
    Assert ($script:calls -contains 'machine check astral-sh.uv') 'The machine-wide check must run.'
}
Check 'A failed per-user upgrade throws with winget''s exit code' {
    $script:userState = 'UpgradeAvailable'; $script:upgradeFixes = $false; $script:upgradeExitCode = -1978335163
    $failure = $null
    try { Update-DevConfigWingetUserPackage -Id 'astral-sh.uv' } catch { $failure = $_.Exception }
    $script:upgradeFixes = $true; $script:upgradeExitCode = 0
    Assert ($failure -is [Runtime.InteropServices.COMException] -and $failure.HResult -eq -1978335163) "Expected a COMException with the exit code: $failure"
}
Check 'Packages without the flag never look at per-user registrations' {
    $script:calls.Clear(); $script:userState = 'Current'
    $null = Invoke-Check (Get-Step 'Git')
    Assert (@($script:calls | Where-Object { $_ -like 'cli list*--scope user*' }).Count -eq 0) "Unexpected per-user query: $($script:calls -join '; ')"
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
