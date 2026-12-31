# Checks the next-sign-in Terminal font schedule without changing the machine: the RunOnce command names an execution
# policy, and a schedule another version of setup left behind is replaced rather than kept.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
. (Join-Path $sourceRoot 'steps\_elevation.ps1')
. (Join-Path $sourceRoot 'steps\_terminal.ps1')
. (Join-Path $sourceRoot 'steps\fonts.ps1')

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

$script:settingsPath = 'C:\Fixture\settings.json'
$script:pending = $null
$script:registered = $null
function Get-DevConfigTerminalSettingsTarget { $script:settingsPath }
function Read-DevConfigTerminalSettings { param($Path) [pscustomobject]@{ profiles = [pscustomobject]@{ defaults = [pscustomobject]@{ font = [pscustomobject]@{ face = 'Consolas' } } } } }
function Test-DevConfigCascadiaFontsInstalled { $true }
function Get-DevConfigPendingTerminalFont { $script:pending }
function Get-DevConfigTerminalFontRunOnceCommand { $script:registered }

$script = Join-Path $sourceRoot 'dev-config.ps1'
$shell = Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'

$Script:DevConfigAllowUnsigned = $true
$command = Get-DevConfigTerminalFontCommand -ScriptPath $script
Assert-Check ($command -like "`"$shell`" -NoProfile -ExecutionPolicy RemoteSigned -File *-ApplyTerminalFont -AllowUnsigned") "The unsigned RunOnce command names RemoteSigned: $command"
$Script:DevConfigAllowUnsigned = $false
$signed = Get-DevConfigTerminalFontCommand -ScriptPath $script
$Script:DevConfigAllowUnsigned = $true
Assert-Check ($signed -like "`"$shell`" -NoProfile -ExecutionPolicy RemoteSigned -File *-ApplyTerminalFont") "The signed RunOnce command keeps RemoteSigned: $signed"
# Setup registers the installed copy in %ProgramData%\CalmOS, so the command's length doesn't depend on where setup started.
$installed = Join-Path $env:TEMP ('font-runonce-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $installed | Out-Null
try {
    $calmOs = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'CalmOS\dev-config.ps1'
    $probe = Join-Path $installed 'dev-config.ps1'
    Set-Content -LiteralPath $probe -Value ''
    $length = (Get-DevConfigTerminalFontCommand -ScriptPath $probe).Length - $probe.Length + $calmOs.Length
    Assert-Check ($length -lt 200) "The unsigned command for the installed copy stays well under the 260-character RunOnce limit ($length)"
} finally {
    Remove-Item -LiteralPath $installed -Recurse -Force
}

$Script:DevConfigAllowUnsigned = $true
function New-Pending([string] $Command) {
    [pscustomobject]@{ Path = $script:settingsPath; FontFace = $Script:CascadiaDefaultFontFace; PreviousFace = 'Consolas'; BackupRequired = $true; Command = $Command }
}
$script:pending = New-Pending $command
$script:registered = $command
Assert-Check (Test-DevConfigCascadiaDefaultFont) 'A schedule this version made counts as done'

$legacy = $command.Replace(' -ExecutionPolicy RemoteSigned', '')
$script:pending = New-Pending $legacy
$script:registered = $legacy
Assert-Check (-not (Test-DevConfigCascadiaDefaultFont)) 'A schedule an older version left, with no policy, is replaced'

$bypass = $command.Replace('-ExecutionPolicy RemoteSigned', '-ExecutionPolicy Bypass')
$script:pending = New-Pending $bypass
$script:registered = $bypass
Assert-Check (-not (Test-DevConfigCascadiaDefaultFont)) 'A schedule an older version left with Bypass is replaced'

$script:pending = New-Pending $command
$script:registered = $null
Assert-Check (-not (Test-DevConfigCascadiaDefaultFont)) 'A schedule whose RunOnce entry was used up is replaced'

# Refreshing an older schedule keeps the backup the scheduling run took, and registers this version's command.
$work = Join-Path $env:TEMP ('font-refresh-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$runOnceKey = 'HKCU:\Software\WdcFontRunOnceChecks-' + [guid]::NewGuid().ToString('N')
try {
    $script:settingsPath = Join-Path $work 'settings.json'
    Set-Content -LiteralPath $script:settingsPath -Value '{"changed":"by the first run"}'
    Set-Content -LiteralPath "$script:settingsPath.bak" -Value '{"original":true}'
    $Script:DevConfigTerminalFontRunOnceKey = $runOnceKey
    $Script:DevConfigTerminalBackedUp = @()
    $script:pending = New-Pending $legacy
    $script:written = $null
    function Invoke-DevConfigTerminalFontLock { param($Action) & $Action }
    function Write-DevConfigTextFile { param($Path, $Content) $script:written = $Content | ConvertFrom-Json }
    function Get-DevConfigTerminalFontCommand { param($ScriptPath) $command }
    Set-DevConfigCascadiaDefaultFont -ScriptPath $script | Out-Null
    Assert-Check ((Get-Content -LiteralPath "$script:settingsPath.bak" -Raw).Trim() -eq '{"original":true}') 'Refreshing an older schedule keeps the original Terminal backup'
    Assert-Check ($Script:DevConfigTerminalBackedUp -contains $script:settingsPath) 'Later steps in this run keep that backup too'
    Assert-Check ($script:written.Command -eq $command -and (Get-ItemProperty -LiteralPath $runOnceKey).'CalmOS-ApplyTerminalFont' -eq $command) 'The marker and RunOnce get this version''s command'

    # Each of these is replaced like a first schedule: no earlier schedule, one that took no backup, and one that can't be read.
    $noBackup = New-Pending $legacy
    $noBackup.BackupRequired = $false
    $cases = [ordered]@{
        'A first schedule backs up the current settings as before'          = { $null }
        'An earlier schedule that took no backup gets a fresh one'          = { $noBackup }
        'An unreadable earlier schedule is replaced instead of blocking setup' = { throw 'The pending Terminal font update is unreadable. Run setup again to reschedule it.' }
    }
    foreach ($case in $cases.GetEnumerator()) {
        Set-Content -LiteralPath "$script:settingsPath.bak" -Value '{"original":true}'
        $Script:DevConfigTerminalBackedUp = @()
        $script:pendingSource = $case.Value
        function Get-DevConfigPendingTerminalFont { & $script:pendingSource }
        $threw = $false
        try { Set-DevConfigCascadiaDefaultFont -ScriptPath $script | Out-Null } catch { $threw = $true }
        Assert-Check (-not $threw -and (Get-Content -LiteralPath "$script:settingsPath.bak" -Raw).Trim() -eq '{"changed":"by the first run"}' -and
            $script:written.Command -eq $command) $case.Key
    }
} finally {
    Remove-Item -LiteralPath $runOnceKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed -gt 0) { exit 1 }
exit 0
