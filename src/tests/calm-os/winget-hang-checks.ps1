# Checks that a WinGet module install or upgrade that never returns can't hang setup. The real child process runs
# against a stand-in Microsoft.WinGet.Client module, so nothing is installed.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$stepsDirectory = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
. (Join-Path $stepsDirectory '_environment.ps1')
. (Join-Path $stepsDirectory '_retry.ps1')
. (Join-Path $stepsDirectory '_winget.ps1')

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
function Expect-Failure([scriptblock] $Action) {
    try { & $Action } catch { return $_ }
    throw 'Expected an error, but the operation succeeded.'
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-winget-hang-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
$pidFile = Join-Path $work 'pids.txt'
# A stand-in module whose Install-WinGetPackage and Update-WinGetPackage behave as $Body says. Each call records its
# process id, so the checks can see how many children ran and that none is left running.
function New-FakeModule([string] $Name, [string] $Body) {
    $folder = Join-Path $work $Name
    $null = New-Item -ItemType Directory -Path $folder
    $escapedPidFile = $pidFile.Replace("'", "''")
    $code = @"
function Invoke-Fake { Add-Content -LiteralPath '$escapedPidFile' -Value `$PID; $Body }
function Install-WinGetPackage { param(`$Id, `$Source, `$Mode, `$MatchOption) Invoke-Fake }
function Update-WinGetPackage { param(`$Id, `$Source, `$Mode, `$MatchOption) Invoke-Fake }
function New-Result([string] `$Status, [int] `$Code) {
    `$r = [pscustomobject]@{ Status = `$Status; ExtendedErrorCode = `$(if (`$Code) { [Runtime.InteropServices.COMException]::new('install error', `$Code) }) }
    `$r | Add-Member ScriptMethod Succeeded { `$this.Status -eq 'Ok' }
    `$r | Add-Member ScriptMethod ErrorMessage { "Install status: `$(`$this.Status)" }
    `$r
}
"@
    Set-Content -LiteralPath (Join-Path $folder 'Microsoft.WinGet.Client.psm1') -Value $code
    $manifest = Join-Path $folder 'Microsoft.WinGet.Client.psd1'
    New-ModuleManifest -Path $manifest -RootModule 'Microsoft.WinGet.Client.psm1' -FunctionsToExport '*'
    return $manifest
}
$modules = @{
    Ok       = New-FakeModule 'ok' "New-Result 'Ok' 0"
    Failed   = New-FakeModule 'failed' "New-Result 'InstallError' -2147024891"
    Source   = New-FakeModule 'source' "throw [Runtime.InteropServices.COMException]::new('source open failed', -1978335163)"
    # Microsoft.WinGet.Client 1.29.380: the installer exits 0, then the call never returns.
    Hang     = New-FakeModule 'hang' 'while ($true) { Start-Sleep -Milliseconds 200 }'
    # The child process can't run, as when a PowerShell 7 upgrade is still replacing its files.
    Crash    = New-FakeModule 'crash' '[Environment]::Exit(-2147450726)'
}
$script:module = $null
function Get-DevConfigWinGetModuleManifest { $script:module }
$realReadBack = ${function:Test-DevConfigWinGetReadBack}
$script:readBack = $false
$script:readBackCalls = 0
function Test-DevConfigWinGetReadBack { param($Operation, $Id) $script:readBackCalls++; $script:readBack }
function Test-DevConfigWingetCliUsable { $false }
$Script:DevConfigWinGetModuleTimeoutSeconds = 20
$Script:DevConfigWinGetReadBackStartSeconds = 1
$Script:DevConfigWinGetReadBackIntervalSeconds = 1
$Script:DevConfigWinGetStuckSeconds = 2

function Use-Module([string] $Name, [bool] $ReadBack = $false) {
    $script:module = $modules[$Name]
    $script:readBack = $ReadBack
    $script:readBackCalls = 0
    $Script:DevConfigWinGetMode = 'Module'
    $Script:DevConfigWingetSourceFailure = $null
    Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
}
function Get-ChildPids { @(Get-Content -LiteralPath $pidFile -ErrorAction SilentlyContinue | ForEach-Object { [int]$_ }) }
function Assert-NoChildLeft {
    foreach ($id in Get-ChildPids) {
        $left = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($left) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue; throw "The WinGet child process $id was left running." }
    }
}

try {
    Check 'The read-back finds the current winget.exe, not the one PATH named before App Installer updated' {
        # On a lived-in machine App Installer updated mid-run; the folder on PATH then refused to run ("Access is denied").
        $script:ran = [Collections.Generic.List[string]]::new()
        function Get-DevConfigSystemToolPath { param($Name) 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.30.319.0_x64__8wekyb3d8bbwe\winget.exe' }
        function Invoke-DevConfigNativeCommand {
            param($FilePath, $Arguments, $TimeoutSeconds)
            $script:ran.Add($FilePath)
            if ($FilePath -eq 'winget.exe') { throw 'Access is denied.' }
            [pscustomobject]@{ ExitCode = $(if ($Arguments -contains '--upgrade-available') { $Script:DevConfigWingetNotFound } else { 0 }); Output = 'Example.Tool' }
        }
        try {
            Assert ((& $realReadBack -Operation Install -Id 'Example.Tool') -eq $true) 'An installed package must read back as in place.'
            Assert ((& $realReadBack -Operation Update -Id 'Example.Tool') -eq $true) 'A current package must read back as upgraded.'
            Assert (@($script:ran | Where-Object { $_ -notlike '*DesktopAppInstaller_1.30.319.0*' }).Count -eq 0) "It ran $($script:ran -join ', ')"
        } finally {
            Remove-Item Function:\Get-DevConfigSystemToolPath, Function:\Invoke-DevConfigNativeCommand -ErrorAction SilentlyContinue
        }
    }

    Check 'When the module process cannot run, winget.exe does the install, under the same deadline' {
        Use-Module Crash
        $script:ran = [Collections.Generic.List[string]]::new()
        function Get-DevConfigSystemToolPath { param($Name) 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.30.319.0_x64__8wekyb3d8bbwe\winget.exe' }
        function Invoke-DevConfigNativeCommand {
            param($FilePath, $Arguments, $TimeoutSeconds)
            $script:ran.Add("$FilePath $($Arguments -join ' ') timeout=$TimeoutSeconds")
            [pscustomobject]@{ ExitCode = 0; Output = '' }
        }
        try {
            Install-DevConfigWingetPackage -Id 'Example.Tool' 6>$null
            Assert ($script:ran.Count -eq 1) "winget.exe must run once: $($script:ran -join ' | ')"
            Assert ($script:ran[0] -like '*DesktopAppInstaller_1.30.319.0*winget.exe install --id Example.Tool --exact*--disable-interactivity timeout=20') "Unexpected command: $($script:ran[0])"
            Assert (@(Get-ChildPids).Count -eq 1) 'The module process must have been tried first.'
        } finally {
            Remove-Item Function:\Get-DevConfigSystemToolPath, Function:\Invoke-DevConfigNativeCommand -ErrorAction SilentlyContinue
        }
    }
    Check 'A module install that returns reports its result without a read-back' {        Use-Module Ok
        # Windows PowerShell can take a few seconds to start the child; no read-back is due before it answers.
        $Script:DevConfigWinGetReadBackStartSeconds = 60
        try { $result = Invoke-DevConfigWinGetModuleCall -Operation Install -Id 'Example.Tool' } finally { $Script:DevConfigWinGetReadBackStartSeconds = 1 }
        Assert ($result.Succeeded() -and $result.Status -eq 'Ok') "Unexpected result: $($result.Status)"
        Assert ($script:readBackCalls -eq 0) 'A finished install must not need a read-back.'
        Assert (@(Get-ChildPids).Count -eq 1) 'The install must run once, in a child process.'
        Assert (@(Get-ChildPids)[0] -ne $PID) 'The module must not run in this process.'
    }

    Check 'A failed module install keeps its status, message, and HRESULT' {
        Use-Module Failed
        $failure = Expect-Failure { Install-DevConfigWingetPackage -Id 'Example.Tool' }
        Assert ($failure.Exception.Message -like '*winget install Example.Tool failed: Install status: InstallError*') "Unexpected error: $($failure.Exception.Message)"
        Assert ($failure.Exception.InnerException.HResult -eq -2147024891) 'The installer HRESULT must be kept.'
    }

    Check 'A module source failure is still recognized as a source outage' {
        Use-Module Source
        $failure = Expect-Failure { Invoke-DevConfigWinGetModuleCall -Operation Update -Id 'Example.Tool' }
        Assert ($failure.Exception.HResult -eq -1978335163) "Unexpected HRESULT: $($failure.Exception.HResult)"
        Assert (Test-DevConfigWingetSourceFailure -Exception $failure.Exception) 'The source retry path must see it.'
    }

    Check 'A module install that never returns is stopped once winget list shows the package, and setup continues' {
        Use-Module Hang -ReadBack $true
        $timer = [Diagnostics.Stopwatch]::StartNew()
        Install-DevConfigWingetPackage -Id 'Example.Tool' 6>$null
        Assert ($timer.Elapsed.TotalSeconds -lt $Script:DevConfigWinGetModuleTimeoutSeconds) 'It must not wait for the full timeout.'
        Assert ($script:readBackCalls -ge 2) 'The package must be seen in place more than once before the child is stopped.'
        Assert (@(Get-ChildPids).Count -eq 1) 'The install must not be retried.'
        Start-Sleep -Milliseconds 500
        Assert-NoChildLeft
    }

    Check 'An upgrade that never returns, with the package never current, fails the step at the timeout' {
        Use-Module Hang -ReadBack $false
        $Script:DevConfigWinGetModuleTimeoutSeconds = 5
        try {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $failure = Expect-Failure { Update-DevConfigWingetPackage -Id 'Example.Tool' 6>$null }
            Assert ($failure.Exception -is [TimeoutException]) "Expected a timeout, got $($failure.Exception.GetType().FullName): $($failure.Exception.Message)"
            Assert ($failure.Exception.Message -like '*winget upgrade Example.Tool*stopped*winget list*') "Unclear message: $($failure.Exception.Message)"
            Assert ($timer.Elapsed.TotalSeconds -lt 30) 'The timeout must bound the wait.'
            Assert (@(Get-ChildPids).Count -eq 1) 'A timed-out upgrade must not be retried.'
            Start-Sleep -Milliseconds 500
            Assert-NoChildLeft
        } finally {
            $Script:DevConfigWinGetModuleTimeoutSeconds = 20
        }
    }

    Check 'A hang the read-back confirms only at the timeout still continues' {
        Use-Module Hang -ReadBack $false
        $Script:DevConfigWinGetModuleTimeoutSeconds = 4
        try {
            # Read-backs say "not yet" while the child runs; the one after the deadline finds it in place.
            function Test-DevConfigWinGetReadBack { param($Operation, $Id) $script:readBackCalls++; $script:readBackCalls -gt 3 }
            Install-DevConfigWingetPackage -Id 'Example.Tool' 6>$null
            Start-Sleep -Milliseconds 500
            Assert-NoChildLeft
        } finally {
            $Script:DevConfigWinGetModuleTimeoutSeconds = 20
            function Test-DevConfigWinGetReadBack { param($Operation, $Id) $script:readBackCalls++; $script:readBack }
        }
    }
} finally {
    foreach ($id in Get-ChildPids) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
