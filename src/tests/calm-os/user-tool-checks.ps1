<#
.SYNOPSIS
  Elevated setup searches only admin-owned folders, takes WinGet from App Installer, and runs per-user tools as the user.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
$stepsDir = Join-Path $sourceRoot 'steps'
. (Join-Path $stepsDir '_elevation.ps1')
. (Join-Path $stepsDir '_environment.ps1')

$script:passed = 0
$script:failed = 0
function Check([string] $Name, [scriptblock] $Action) {
    try {
        & $Action
        $script:passed++
        Write-Host "PASS  $Name"
    } catch {
        $script:failed++
        Write-Host "FAIL  $Name`: $($_.Exception.Message)" -ForegroundColor Red
    }
}
function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}
function Split-PathList([string] $Value) {
    return @($Value -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') } | Where-Object { $_ })
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('user-tool-checks-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$originalPath = $env:Path
try {
    $machine = @(Split-PathList ([Environment]::GetEnvironmentVariable('Path', 'Machine')))
    $userOnly = @(Split-PathList ([Environment]::GetEnvironmentVariable('Path', 'User')) | Where-Object { $_ -notin $machine })
    $fixtureWinget = 'C:\Fixture\WindowsApps\Microsoft.DesktopAppInstaller_1.0.0.0_x64__8wekyb3d8bbwe\winget.exe'
    function Get-DevConfigSystemToolPath { param($Name) $fixtureWinget }

    Check 'Elevated setup refreshes PATH from the machine PATH only, with App Installer first' {
        function Test-DevConfigIsAdmin { $true }
        $Script:DevConfigMachinePathOnly = $true
        Update-DevConfigSessionPath
        $entries = @(Split-PathList $env:Path)
        Assert ($entries[0] -eq [IO.Path]::GetDirectoryName($fixtureWinget)) "PATH must start with App Installer: $($entries[0])"
        foreach ($entry in $userOnly) {
            Assert ($entry -notin $entries) "A user PATH folder stayed on the elevated PATH: $entry"
        }
        foreach ($entry in $machine) {
            Assert ($entry -in $entries) "A machine PATH folder went missing: $entry"
        }
    }

    Check 'Unelevated runs and other callers keep the user PATH' {
        foreach ($case in @(@{ Admin = $false; Only = $true }, @{ Admin = $true; Only = $false })) {
            $admin = $case.Admin
            function Test-DevConfigIsAdmin { $admin }
            $Script:DevConfigMachinePathOnly = $case.Only
            Update-DevConfigSessionPath
            $entries = @(Split-PathList $env:Path)
            Assert ([IO.Path]::GetDirectoryName($fixtureWinget) -notin $entries) 'Only the trimmed elevated PATH adds App Installer.'
            foreach ($entry in $userOnly) {
                Assert ($entry -in $entries) "The user PATH folder was dropped: $entry"
            }
        }
    }
    Remove-Item Function:\Test-DevConfigIsAdmin, Function:\Get-DevConfigSystemToolPath
    $Script:DevConfigMachinePathOnly = $false
    $env:Path = $originalPath
    . (Join-Path $stepsDir '_elevation.ps1')

    Check 'WinGet is accepted only from the App Installer package under Program Files\WindowsApps' {
        $root = Join-Path $work 'ProgramFiles'
        $trusted = Join-Path $root 'WindowsApps\Microsoft.DesktopAppInstaller_1.25.0.0_x64__8wekyb3d8bbwe'
        $userCopy = Join-Path $work 'UserApps\Microsoft.DesktopAppInstaller_9.0.0.0_x64__8wekyb3d8bbwe'
        foreach ($dir in @($trusted, $userCopy, (Join-Path $root 'Escape'))) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $dir 'winget.exe'), '')
        }
        function Get-DevConfigProgramFilesRoots { , @($root) }
        $script:packages = @()
        function Get-AppxPackage { param($Name) $script:packages }

        $script:packages = @(
            [pscustomobject]@{ Version = '9.0.0.0'; InstallLocation = $userCopy }
            [pscustomobject]@{ Version = '8.0.0.0'; InstallLocation = (Join-Path $root 'WindowsApps\Microsoft.DesktopAppInstaller_x\..\..\Escape') }
            [pscustomobject]@{ Version = '1.25.0.0'; InstallLocation = $trusted }
        )
        $found = Get-DevConfigSystemToolPath -Name 'winget.exe'
        Assert ($found -eq (Join-Path $trusted 'winget.exe')) "Expected the App Installer copy, got $found"

        $script:packages = @($script:packages | Select-Object -First 2)
        Assert ($null -eq (Get-DevConfigSystemToolPath -Name 'winget.exe')) 'A copy outside Program Files\WindowsApps must be refused.'
        Remove-Item Function:\Get-DevConfigProgramFilesRoots, Function:\Get-AppxPackage
        . (Join-Path $stepsDir '_elevation.ps1')
    }

    Check 'Per-user tools and per-user cleanup run through the user, by bare name' {
        $script:unelevated = @()
        function Invoke-DevConfigUnelevatedCommand {
            param($FilePath, $Arguments, $TimeoutSeconds)
            $script:unelevated += $FilePath
            [pscustomobject]@{ ExitCode = 0; Output = '' }
        }
        Invoke-DevConfigCleanupCommand -FilePath 'no-such-tool-on-the-elevated-path' -Arguments @('x') -Unelevated | Out-Null
        if (-not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
            Invoke-DevConfigUserTool -Name 'copilot' -Arguments @('plugin', 'list') | Out-Null
            Assert ($script:unelevated -contains 'copilot') 'Invoke-DevConfigUserTool must run the tool as the user.'
        }
        Assert ($script:unelevated[0] -eq 'no-such-tool-on-the-elevated-path') "Cleanup must hand the bare name to the user: $($script:unelevated[0])"
        Remove-Item Function:\Invoke-DevConfigUnelevatedCommand
        . (Join-Path $stepsDir '_elevation.ps1')
    }

    Check 'Step files never resolve or run a per-user tool in the elevated process' {
        $perUser = @('copilot', 'rustup', 'npm', 'npm.cmd', 'tsc', 'code', 'code.cmd', 'uv', 'pymanager', 'pymanager.exe')
        $problems = @()
        foreach ($file in Get-ChildItem -LiteralPath $stepsDir -Filter *.ps1) {
            $tokens = $null
            $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            foreach ($command in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) {
                $name = $command.GetCommandName()
                $elements = @($command.CommandElements)
                $target = $null
                for ($i = 1; $i -lt $elements.Count; $i++) {
                    $element = $elements[$i]
                    if ($element -is [Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -in @('FilePath', 'Name') -and ($i + 1) -lt $elements.Count) {
                        $target = $elements[$i + 1].Extent.Text.Trim("'", '"')
                    } elseif ($null -eq $target -and $i -eq 1 -and $element -isnot [Management.Automation.Language.CommandParameterAst]) {
                        $target = $element.Extent.Text.Trim("'", '"')
                    }
                }
                $isPerUser = $target -in $perUser -or $target -match '^\$pymanager$'
                if (-not $isPerUser) { continue }
                $unelevated = @($elements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Unelevated' }).Count -gt 0
                if ($name -in @('Get-Command', 'Invoke-DevConfigNativeCommand', 'Invoke-DevConfigProcess') -or
                    ($name -eq 'Invoke-DevConfigCleanupCommand' -and -not $unelevated)) {
                    $problems += "$($file.Name):$($command.Extent.StartLineNumber) $($command.Extent.Text)"
                }
            }
        }
        Assert ($problems.Count -eq 0) "Per-user tools run elevated:`n$($problems -join "`n")"
    }

    Check 'dev-config.ps1 trims PATH right after elevating, before PowerShell 7 or any phase runs' {
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'dev-config.ps1'), [ref]$tokens, [ref]$errors)
        $statements = @($ast.EndBlock.Statements)
        $flag = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -match '^\$Script:DevConfigMachinePathOnly\s*=\s*\$true$' })
        $elevate = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -like 'Invoke-DevConfigElevate *' })
        $refresh = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -eq 'Update-DevConfigSessionPath' })
        $ensure = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -match 'Invoke-DevConfigEnsurePwsh' })
        Assert ($flag -ge 0 -and $flag -lt $elevate) 'The machine-PATH flag must be set before elevating.'
        Assert ($refresh -eq $elevate + 1) 'PATH must be refreshed right after Invoke-DevConfigElevate.'
        Assert ($ensure -gt $refresh) 'PowerShell 7 setup must run after the PATH refresh.'
    }
} finally {
    $env:Path = $originalPath
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed -gt 0) { exit 1 }
