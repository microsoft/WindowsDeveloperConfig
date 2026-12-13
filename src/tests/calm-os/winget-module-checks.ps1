# Checks that elevated setup loads the WinGet module and PowerShell 7 only from admin-owned locations, without
# installing anything: module folders are fakes in a temp folder that stands in for Program Files.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
. (Join-Path $sourceRoot 'steps\_environment.ps1')
. (Join-Path $sourceRoot 'steps\_winget.ps1')
. (Join-Path $sourceRoot 'steps\_elevation.ps1')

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

function New-FakeModule([string] $Root, [string] $Version) {
    $folder = Join-Path $Root "Microsoft.WinGet.Client\$Version"
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $folder 'Microsoft.WinGet.Client.psd1') -Value "@{ ModuleVersion = '$Version' }"
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-winget-module-' + [guid]::NewGuid().ToString('N'))
$savedModulePath = $env:PSModulePath
try {
    $programFiles = Join-Path $work 'Program Files'
    $userModules = Join-Path $work 'Users\Someone\Documents\PowerShell\Modules'

    Assert-Check ($null -eq (Get-DevConfigWinGetModuleManifest -ProgramFiles $programFiles)) 'No admin-owned copy means no manifest'

    # A newer copy in the user's Documents, even on PSModulePath, never wins.
    New-FakeModule -Root $userModules -Version '9.9.9'
    $env:PSModulePath = "$userModules;$savedModulePath"
    Assert-Check ($null -eq (Get-DevConfigWinGetModuleManifest -ProgramFiles $programFiles)) 'A copy only in Documents is not used'

    $editionRoot = if ($PSVersionTable.PSEdition -eq 'Core') { 'PowerShell\Modules' } else { 'WindowsPowerShell\Modules' }
    New-FakeModule -Root (Join-Path $programFiles $editionRoot) -Version '1.2.3'
    New-FakeModule -Root (Join-Path $programFiles $editionRoot) -Version '1.10.0'
    New-Item -ItemType Directory -Path (Join-Path $programFiles "$editionRoot\Microsoft.WinGet.Client\not-a-version") -Force | Out-Null
    $manifest = Get-DevConfigWinGetModuleManifest -ProgramFiles $programFiles
    $expected = Join-Path $programFiles "$editionRoot\Microsoft.WinGet.Client\1.10.0\Microsoft.WinGet.Client.psd1"
    Assert-Check ($manifest -eq $expected) "The newest admin-owned copy is picked by version, not by name order ($manifest)"

    # A runspace (PowerShell 7 puts the user's module folder back when one opens) leaves the path admin-only afterward.
    $env:PSModulePath = "$userModules;$savedModulePath"
    $null = Invoke-DevConfigNativeCommand -FilePath (Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe') -Arguments @('/c', 'exit 0') -TimeoutSeconds 30
    Assert-Check (@($env:PSModulePath -split ';' | Where-Object { $_ -like "$work*" -or $_ -like '*\Documents\*' }).Count -eq 0) "No user folder is on the module path after a runspace: $env:PSModulePath"
    $environment = [IO.File]::ReadAllText((Join-Path $sourceRoot 'steps\_environment.ps1'))
    $resets = [regex]::Matches($environment, '\$env:PSModulePath = \[string\]::Join')
    Assert-Check ($resets.Count -eq 2) 'Reset-DevConfigModulePath and the command runspace both reset the module path'
    $engine = [IO.File]::ReadAllText((Join-Path $sourceRoot 'dev-config.ps1'))
    Assert-Check ($engine -match 'Reset-DevConfigModulePath\s+Invoke-DevConfigWorkloadPhase') 'Every phase starts with the module path reset'
    # The limited task's script runs on its own: every helper it calls must be inside it.
    $taskOutput = [IO.Path]::GetTempFileName()
    try {
        $script = Get-DevConfigUnelevatedScript -FilePath (Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe') -Arguments @('/c', 'echo unelevated-ok') -OutputPath $taskOutput -TimeoutSeconds 60
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        & (Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -EncodedCommand $encoded | Out-Null
        $taskExit = $LASTEXITCODE
        $taskText = [IO.File]::ReadAllText($taskOutput)
        if (Test-DevConfigIsAdmin) {
            Assert-Check ($taskExit -eq 1 -and $taskText -match 'got administrator rights') "The task script refuses administrator rights (exit $taskExit): $($taskText.Trim())"
        } else {
            Assert-Check ($taskExit -eq 0 -and $taskText -match 'unelevated-ok') "The unelevated task script runs by itself (exit $taskExit): $($taskText.Trim())"
        }
    } finally {
        Remove-Item -LiteralPath $taskOutput -Force -ErrorAction SilentlyContinue
    }
    $winget = [IO.File]::ReadAllText((Join-Path $sourceRoot 'steps\_winget.ps1'))
    Assert-Check ($winget -notmatch 'Import-Module\s+-Name\s+Microsoft\.WinGet\.Client') 'The WinGet module is never imported by name'
    Assert-Check ($winget -notmatch 'Get-Module\s+-ListAvailable\s+-Name\s+Microsoft\.WinGet\.Client') 'Whether the module is installed is decided from admin-owned folders only'
    Assert-Check ($winget -match 'Install-Module -Name Microsoft\.WinGet\.Client [^\r\n]*-Scope AllUsers') 'The module installs for all users'

    $profileStep = [IO.File]::ReadAllText((Join-Path $sourceRoot 'steps\powershell-profile.ps1'))
    Assert-Check ($profileStep -notmatch "Get-Command\s+'?pwsh") 'The profile step never runs a pwsh.exe found on PATH'
    Assert-Check ($profileStep -match 'Get-DevConfigPwshExe') 'The profile step asks the admin-owned PowerShell 7 for $PROFILE'
} finally {
    $env:PSModulePath = $savedModulePath
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
