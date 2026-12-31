# Checks -NoWait without changing the machine: no key wait, and the switch survives every relaunch.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
. (Join-Path $sourceRoot 'steps\_console.ps1')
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

$Script:DevConfigNoWait = $true
$timer = [Diagnostics.Stopwatch]::StartNew()
$output = Wait-DevConfigKeyPress -TimeoutSeconds 30 6>&1 | Out-String
Assert-Check ($timer.Elapsed.TotalSeconds -lt 2 -and -not $output.Trim()) 'With -NoWait the closing wait returns at once and prints nothing'
$Script:DevConfigNoWait = $false

$arguments = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Uninstall -NoWait) -join ' '
Assert-Check ($arguments -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -Action Uninstall -NoElevate -NoWait') "Relaunch keeps -NoWait: $arguments"
$arguments = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Full -Resumed -RequestElevation -NoWait) -join ' '
Assert-Check ($arguments -like '*-Resumed -NoWait') "Reboot resume keeps -NoWait: $arguments"
Assert-Check ((Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Full) -notcontains '-NoWait') 'Without -NoWait the command line is unchanged'
Assert-Check ((Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -ApplyTerminalFont -NoWait) -notcontains '-NoWait') 'The Terminal font helper never gets -NoWait'

# Every relaunch, signed or not, names RemoteSigned: a task or RunOnce starts it with no policy of its own.
$arguments = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -ApplyTerminalFont -AllowUnsigned) -join ' '
Assert-Check ($arguments -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -ApplyTerminalFont -AllowUnsigned') "The unsigned font helper names RemoteSigned: $arguments"
$arguments = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -ApplyTerminalFont) -join ' '
Assert-Check ($arguments -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -ApplyTerminalFont') "The signed font helper keeps RemoteSigned: $arguments"
$arguments = (Get-DevConfigRelaunchArguments -ScriptPath 'C:\Setup\dev-config.ps1' -Action Full -AllowUnsigned) -join ' '
Assert-Check ($arguments -ceq '-NoProfile -ExecutionPolicy RemoteSigned -File "C:\Setup\dev-config.ps1" -Action Full -NoElevate -AllowUnsigned') "Other unsigned relaunches name RemoteSigned too: $arguments"

$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'bootstrap.ps1'), [ref]$null, [ref]$null)
$blocks = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.ParamBlockAst] }, $true) |
    Where-Object { $_.Parameters.Name.VariablePath.UserPath -contains 'PlanOnly' })
Assert-Check ($blocks.Count -eq 4 -and @($blocks | Where-Object { $_.Parameters.Name.VariablePath.UserPath -notcontains 'NoWait' }).Count -eq 0) 'Every bootstrap parameter block takes -NoWait'
$engine = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'dev-config.ps1'), [ref]$null, [ref]$null)
Assert-Check ($engine.ParamBlock.Parameters.Name.VariablePath.UserPath -contains 'NoWait') 'dev-config.ps1 takes -NoWait'
$text = [IO.File]::ReadAllText((Join-Path $sourceRoot 'dev-config.ps1'))
$set = $text.IndexOf('$Script:DevConfigNoWait = [bool]$NoWait')
$firstWait = $text.IndexOf('Wait-DevConfigKeyPress')
Assert-Check ($set -ge 0 -and $set -lt $firstWait) 'dev-config.ps1 reads -NoWait before its first possible wait'

# Every relaunch passes it on: removing any caller's -NoWait must fail here.
$steps = Join-Path $sourceRoot 'steps'
$calls = foreach ($file in @((Join-Path $sourceRoot 'dev-config.ps1'), (Join-Path $steps '_elevation.ps1'), (Join-Path $steps '_pwsh-bootstrap.ps1'), (Join-Path $steps '_reboot-resume.ps1'))) {
    $parsed = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    $parsed.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -in @('Get-DevConfigRelaunchArguments', 'Invoke-DevConfigElevate', 'Invoke-DevConfigEnsurePwsh', 'Invoke-DevConfigEnsureCleanupShell')
    }, $true) | Where-Object { $_.Extent.Text -notmatch '-ApplyTerminalFont' } | ForEach-Object {
        [pscustomobject]@{ File = Split-Path $file -Leaf; Line = $_.Extent.StartLineNumber; Text = $_.Extent.Text }
    }
}
# The machine phase a driver starts never waits: the driver does, so it passes a bare -NoWait.
$missing = @($calls | Where-Object { $_.Text -notmatch '-NoWait(:\$(Script:DevConfig)?NoWait)?(\s|$)' })
Assert-Check ($calls.Count -ge 6 -and $missing.Count -eq 0) "Every relaunch call passes -NoWait ($($calls.Count) calls; missing: $(($missing | ForEach-Object { "$($_.File):$($_.Line)" }) -join ', '))"

$bootstrapText = [IO.File]::ReadAllText((Join-Path $sourceRoot 'bootstrap.ps1'))
Assert-Check (([regex]::Matches($bootstrapText, "if \(\`$NoWait\) \{ \`$arguments \+= '-NoWait' \}")).Count -eq 2) 'Bootstrap passes -NoWait to the child bootstrap and to dev-config.ps1'
Assert-Check (([regex]::Matches($bootstrapText, "if \(\`$NoWait\) \{ \`$command \+= ' -NoWait' \}")).Count -eq 2) 'Bootstrap puts -NoWait in the elevated command and the -NoLaunch command'
Assert-Check ($bootstrapText -match '-NoWait:\$NoWait') 'The elevation command is built with -NoWait'
Assert-Check (([regex]::Matches($bootstrapText, "if \(\`$NoWait\) \{ ' -NoWait' \}")).Count -eq 1) 'The elevated -NoLaunch hint shows -NoWait'

# -Scenario refuses it before anything runs.
$bootstrapFunction = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-CalmOsBootstrap' }, $true)
. ([scriptblock]::Create($bootstrapFunction.Extent.Text))
$refused = $null
try { Invoke-CalmOsBootstrap -Scenario cuda -NoWait 6>$null } catch { $refused = $_.Exception.Message }
Assert-Check ($refused -like '*-NoWait*-Scenario*') "-Scenario refuses -NoWait: $refused"
Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
