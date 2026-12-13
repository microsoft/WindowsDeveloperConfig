# Checks that a per-user uv counts and is upgraded as the user, without running winget.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$stepsDirectory = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
. (Join-Path $stepsDirectory '_environment.ps1')
. (Join-Path $stepsDirectory '_winget.ps1')
. (Join-Path $stepsDirectory '_registry.ps1')
. (Join-Path $stepsDirectory '_definitions.ps1')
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
function Test-DevConfigIsAdmin { $true }
function Test-DevConfigRunsForSignedInUser { $script:forSignedInUser }
# The per-user registration is read from a throwaway key, standing in for the user's uninstall list.
$Script:DevConfigUserUninstallKey = "HKCU:\Software\DevConfigTests\uv-user-scope-$([guid]::NewGuid().ToString('N'))"
function Set-UserRegistration([string] $State) {
    $script:userState = $State
    Remove-Item -LiteralPath $Script:DevConfigUserUninstallKey -Recurse -Force -ErrorAction SilentlyContinue
    $null = New-Item -Path $Script:DevConfigUserUninstallKey -Force
    if ($State -ne 'Absent') {
        $key = New-Item -Path (Join-Path $Script:DevConfigUserUninstallKey 'astral-sh.uv_Microsoft.Winget.Source_8wekyb3d8bbwe')
        $null = New-ItemProperty -LiteralPath $key.PSPath -Name WinGetPackageIdentifier -Value 'astral-sh.uv'
        $null = New-ItemProperty -LiteralPath $key.PSPath -Name DisplayVersion -Value $script:userVersion
    }
}
$script:userVersion = '0.13.15'
# setup normally uses the WinGet module, and winget.exe may not run from the elevated process at all.
$Script:DevConfigWinGetMode = 'Module'
function Test-DevConfigWingetCliUsable { $false }
function Invoke-DevConfigWingetCli { param($Arguments) throw "winget.exe was used: $($Arguments -join ' ')" }
function Invoke-DevConfigWingetSourceOperation { param($Name, $ScriptBlock, [switch] $RetryPackageFailure) & $ScriptBlock }
# The package query sees the user's copy, as the WinGet module does from an elevated process.
function Get-DevConfigWingetPackageState {
    param($Id)
    $script:calls.Add("package query $Id")
    [pscustomobject]@{ State = $(if ($script:userState -eq 'Absent') { 'Absent' } else { $script:userState }); Package = $null }
}
# The real helper runs with the signed-in user's limited token; the account gate is tested separately.
function Invoke-DevConfigUserTool {
    param($Name, $Arguments, $TimeoutSeconds)
    $script:calls.Add("$Name $($Arguments -join ' ') (as user)")
    if ($script:upgradeFixes) { Set-UserRegistration 'Current' }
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
# Setup only looks at each operation's install side.
function New-DevConfigOperation { param($Name, $Install, $Uninstall) $Install }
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

try {
    Check 'The user registration is found by its key name or by its WinGet id' {
        Set-UserRegistration 'Current'
        Assert ($null -ne (Get-DevConfigWingetUserRegistration -Id 'astral-sh.uv')) 'The portable key name must match.'
        Set-UserRegistration 'Absent'
        $key = New-Item -Path (Join-Path $Script:DevConfigUserUninstallKey 'SomeProductCode')
        $null = New-ItemProperty -LiteralPath $key.PSPath -Name WinGetPackageIdentifier -Value 'astral-sh.uv'
        Assert ($null -ne (Get-DevConfigWingetUserRegistration -Id 'astral-sh.uv')) 'The WinGetPackageIdentifier value must match.'
        Set-UserRegistration 'Absent'
        $null = New-Item -Path (Join-Path $Script:DevConfigUserUninstallKey 'astral-sh.uvx-other_Microsoft.Winget.Source_8wekyb3d8bbwe')
        Assert ($null -eq (Get-DevConfigWingetUserRegistration -Id 'astral-sh.uv')) 'Another id that starts the same must not match.'
    }

    # The v0.3.11 gate failure (#1152): setup on the WinGet module, winget.exe unusable, uv installed per-user and out of
    # date. The earlier check listed through winget.exe, called that "no per-user copy", and ran the machine install,
    # which WinGet refused with 0x8A15007D.
    Check 'With only the WinGet module, an outdated per-user uv is upgraded as the user, not installed machine-wide' {
        $script:calls.Clear(); Set-UserRegistration 'UpgradeAvailable'; $script:unverified = $null
        $step = Get-Step 'UV'
        Assert (-not (Invoke-Check $step)) 'An outdated per-user copy must not count as done.'
        Invoke-Apply $step
        $upgrade = @($script:calls | Where-Object { $_ -like 'winget.exe upgrade*' })
        Assert ($upgrade.Count -eq 1 -and $upgrade[0] -like '*--id astral-sh.uv --exact --source winget --scope user*(as user)') "Unexpected upgrade: $($script:calls -join '; ')"
        Assert (@($script:calls | Where-Object { $_ -like 'machine*' }).Count -eq 0) "Unexpected machine call: $($script:calls -join '; ')"
        Assert ($null -eq $script:unverified) "Unexpectedly unverified: $script:unverified"
    }

    Check 'A current per-user uv counts as done and nothing machine-wide is checked' {
        $script:calls.Clear(); Set-UserRegistration 'Current'
        Assert (Invoke-Check (Get-Step 'UV')) 'A current per-user copy must count as done.'
        Assert (@($script:calls | Where-Object { $_ -like 'machine*' }).Count -eq 0) "Unexpected machine call: $($script:calls -join '; ')"
    }

    Check 'A per-user uv the package query cannot see still counts as installed' {
        $script:calls.Clear(); Set-UserRegistration 'Current'
        function Get-DevConfigWingetPackageState { param($Id) [pscustomobject]@{ State = 'Absent'; Package = $null } }
        try {
            Assert ((Get-DevConfigWingetUserScopeState -Id 'astral-sh.uv') -eq 'Current') 'A registered per-user copy must count.'
        } finally {
            Remove-Item Function:\Get-DevConfigWingetPackageState
        }
    }

    Check 'An older per-user uv next to a current machine-wide one is still upgraded' {
        $script:userVersion = '0.9.0'; Set-UserRegistration 'Current'
        function Get-DevConfigWingetPackageState { param($Id) [pscustomobject]@{ State = 'Current'; Package = [pscustomobject]@{ InstalledVersion = '0.13.15' } } }
        try {
            Assert ((Get-DevConfigWingetUserScopeState -Id 'astral-sh.uv') -eq 'UpgradeAvailable') 'The older user copy must be upgraded.'
        } finally {
            Remove-Item Function:\Get-DevConfigWingetPackageState
            $script:userVersion = '0.13.15'
        }
    }
    Check 'An upgrade the catalog never confirms is reported as unverified' {
        Set-UserRegistration 'UpgradeAvailable'; $script:upgradeFixes = $false; $script:unverified = $null
        Invoke-Apply (Get-Step 'UV')
        $script:upgradeFixes = $true
        Assert ($script:unverified -like '*per-user astral-sh.uv*') "Expected an unverified note: $script:unverified"
    }

    Check 'Without a per-user uv the machine-wide install runs as before' {
        $script:calls.Clear(); Set-UserRegistration 'Absent'
        $step = Get-Step 'UV'
        Assert (-not (Invoke-Check $step)) 'A missing uv must not count as done.'
        Assert ($script:calls -contains 'machine check astral-sh.uv') 'The machine-wide check must run.'
        Invoke-Apply $step
        Assert ($script:calls -contains 'machine install astral-sh.uv') "Expected a machine install: $($script:calls -join '; ')"
        Assert (@($script:calls | Where-Object { $_ -like 'winget.exe upgrade*' }).Count -eq 0) 'No per-user upgrade may run.'
    }

    Check 'A per-user copy that appears after the check is upgraded, not installed over' {
        $script:calls.Clear(); Set-UserRegistration 'Absent'
        $step = Get-Step 'UV'
        $null = Invoke-Check $step
        Set-UserRegistration 'UpgradeAvailable'
        Invoke-Apply $step
        Assert (@($script:calls | Where-Object { $_ -eq 'machine install astral-sh.uv' }).Count -eq 0) 'The machine install must not run over a per-user copy.'
        Assert (@($script:calls | Where-Object { $_ -like 'winget.exe upgrade --id astral-sh.uv*--scope user*(as user)' }).Count -eq 1) "Expected one per-user upgrade: $($script:calls -join '; ')"
    }

    Check "Another account's per-user copy stops with a clear message, not a machine install" {
        $script:calls.Clear(); Set-UserRegistration 'UpgradeAvailable'; $script:forSignedInUser = $false
        $failure = $null
        try { Invoke-Apply (Get-Step 'UV') } catch { $failure = $_.Exception.Message }
        $script:forSignedInUser = $true
        Assert ($failure -like '*is installed for * only*') "Expected a clear message: $failure"
        Assert (@($script:calls | Where-Object { $_ -like 'machine install*' -or $_ -like 'winget.exe upgrade*' }).Count -eq 0) "Nothing may be installed or upgraded: $($script:calls -join '; ')"
    }

    Check 'A failed per-user upgrade throws with winget''s exit code' {
        Set-UserRegistration 'UpgradeAvailable'; $script:upgradeFixes = $false; $script:upgradeExitCode = -1978335163
        $failure = $null
        try { Update-DevConfigWingetUserPackage -Id 'astral-sh.uv' } catch { $failure = $_.Exception }
        $script:upgradeFixes = $true; $script:upgradeExitCode = 0
        Assert ($failure -is [Runtime.InteropServices.COMException] -and $failure.HResult -eq -1978335163) "Expected a COMException with the exit code: $failure"
    }

    Check 'Packages without the flag never look at per-user registrations' {
        $script:calls.Clear(); Set-UserRegistration 'Current'
        $null = Invoke-Check (Get-Step 'Git')
        Assert (@($script:calls | Where-Object { $_ -like 'package query*' }).Count -eq 0) "Unexpected per-user lookup: $($script:calls -join '; ')"
    }
} finally {
    Remove-Item -LiteralPath $Script:DevConfigUserUninstallKey -Recurse -Force -ErrorAction SilentlyContinue
    # The shared parent goes only when no other test still has a key under it.
    $parent = Split-Path $Script:DevConfigUserUninstallKey
    if ((Test-Path -LiteralPath $parent) -and -not (Get-ChildItem -LiteralPath $parent)) { Remove-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue }
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }