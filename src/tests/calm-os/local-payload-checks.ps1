# Checks -PayloadPath without changing the machine: validation, no network before UAC, the admin-only check, and that
# the UAC launcher checks a local payload before running anything from it.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$bootstrapPath = (Resolve-Path (Join-Path $PSScriptRoot '..\..\windows-dev-config\bootstrap.ps1')).Path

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
function Get-Failure([scriptblock] $Script) {
    try { & $Script | Out-Null; return '' } catch { return $_.Exception.Message }
}

$ast = [Management.Automation.Language.Parser]::ParseFile($bootstrapPath, [ref]$null, [ref]$null)
function Get-BootstrapFunction([string] $Name) {
    $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true).Extent.Text
}
foreach ($name in @('ConvertFrom-CalmOsPayloadSha256', 'Get-CalmOsSha256', 'Assert-CalmOsPayloadSha256', 'Assert-CalmOsAdminOnlyTree', 'Get-CalmOsElevationCommand')) {
    . ([scriptblock]::Create((Get-BootstrapFunction $name)))
}
$realAdminCheck = ${function:Assert-CalmOsAdminOnlyTree}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("local-payload-checks-" + [guid]::NewGuid().ToString('N'))
$payload = Join-Path $testRoot 'payload'
$setup = Join-Path $payload 'src\windows-dev-config'
$null = New-Item -ItemType Directory -Path (Join-Path $setup 'steps') -Force
$savedModulePath = $env:PSModulePath
try {
    $argumentLog = Join-Path $testRoot 'child-arguments.txt'
    $bootstrapText = "param([string] `$PayloadPath)`r`n(@(`$args) + @('-PayloadPath', `$PayloadPath)) -join '|' | Set-Content -LiteralPath '$argumentLog'`r`nexit 0`r`n"
    [IO.File]::WriteAllText((Join-Path $setup 'bootstrap.ps1'), $bootstrapText)
    $securityText = @'
$global:LocalPayloadSecurityRan = $true
function New-DevConfigProtectedDirectory([string] $Path) {
    (New-Item -ItemType Directory -Path (Join-Path $global:LocalPayloadRoot (Split-Path -Leaf $Path)) -Force).FullName
}
function Assert-DevConfigProtectedTree([string] $Directory) { }
'@
    [IO.File]::WriteAllText((Join-Path $setup 'steps\_security.ps1'), $securityText)
    $securityDigest = (Get-FileHash -LiteralPath (Join-Path $setup 'steps\_security.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
    $bootstrapDigest = (Get-FileHash -LiteralPath (Join-Path $setup 'bootstrap.ps1') -Algorithm SHA256).Hash.ToLowerInvariant()
    $tree = 'c' * 64
    $pin = "bootstrap.ps1=$tree,steps/_security.ps1=$tree,tree=$tree"

    # Validation, before anything else happens.
    . ([scriptblock]::Create((Get-BootstrapFunction 'Invoke-CalmOsBootstrap')))
    foreach ($case in @(
            @{ Path = 'relative\payload'; Expect = '*full path of a local folder*'; Label = 'A relative path' },
            @{ Path = '\Staging\payload'; Expect = '*full path of a local folder*'; Label = 'A path without a drive' },
            @{ Path = 'C:payload'; Expect = '*full path of a local folder*'; Label = 'A drive-relative path' },
            @{ Path = '\\server\share\payload'; Expect = '*full path of a local folder*'; Label = 'A network path' },
            @{ Path = 'C:\'; Expect = '*full path of a local folder*'; Label = 'A drive root' },
            @{ Path = 'C:\ProgramData\PAYLOA~1'; Expect = '*not short names*'; Label = 'A short name' }
        )) {
        $path = $case.Path
        $message = Get-Failure { Invoke-CalmOsBootstrap -PayloadPath $path -AllowUnsigned -PayloadSha256 $pin 6>$null }
        $env:PSModulePath = $savedModulePath
        Assert-Check ($message -like $case.Expect) "$($case.Label) is refused: $message"
    }
    $message = Get-Failure { Invoke-CalmOsBootstrap -PayloadPath $payload -AllowUnsigned 6>$null }
    $env:PSModulePath = $savedModulePath
    Assert-Check ($message -like '*needs -PayloadSha256*') "An unsigned local payload must be pinned: $message"
    $message = Get-Failure { Invoke-CalmOsBootstrap -PayloadPath $payload -AllowUnsigned -PayloadSha256 $pin -InstallRoot (Join-Path $payload 'install') 6>$null }
    $env:PSModulePath = $savedModulePath
    Assert-Check ($message -like '*separate folders*') "An install root inside the payload is refused: $message"

    # Before UAC: no ref lookup or download, and the elevated command carries the folder and the admin-only check.
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')) {
        function Start-Process {
            param($FilePath, $ArgumentList, $Verb, [switch] $Wait, [switch] $PassThru)
            $script:elevation = $ArgumentList
            [pscustomobject]@{ ExitCode = 0 } | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { } -PassThru
        }
        $script:elevation = $null
        # A ref that doesn't exist fails the lookup, so reaching the UAC prompt shows no lookup ran.
        $message = Get-Failure { Invoke-CalmOsBootstrap -PayloadPath "$payload\" -AllowUnsigned -PayloadSha256 $pin -Ref 'no-such-ref-for-local-payload' -NoWait 6>$null }
        $env:PSModulePath = $savedModulePath
        Remove-Item Function:\Start-Process
        $command = if ($script:elevation) { $script:elevation[-1] } else { '' }
        Assert-Check (-not $message -and $command) "A local payload reaches the UAC prompt without a ref lookup: $message"
        Assert-Check ($command.Contains("-PayloadPath '$payload'") -and $command.Contains('function Assert-CalmOsAdminOnlyTree {')) 'The elevated command passes the folder, normalized, and the admin-only check'
    }

    # The admin-only check.
    $message = Get-Failure { & $realAdminCheck -Directory $payload }
    Assert-Check ($message -like '*Setup was not started*') "A folder in the user's profile is refused: $message"
    $message = Get-Failure { & $realAdminCheck -Directory (Join-Path $env:windir 'System32\drivers\etc') }
    Assert-Check (-not $message) "A folder only TrustedInstaller and administrators can change passes: $message"
    $message = Get-Failure { & $realAdminCheck -Directory (Join-Path $payload 'missing') }
    Assert-Check ($message -like '*C:\Users\*Setup was not started*' -and $message -notlike '*missing*') "The check stops at the first unsafe folder from the drive root down: $message"

    # The UAC launcher with a local payload. The admin-only check is replaced so the test folder counts.
    $launcherAst = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$launcher'
    }, $true)
    $launcher = $launcherAst.Right.Expression.ScriptBlock.GetScriptBlock()
    function Assert-CalmOsAdminOnlyTree { param($Directory) $global:LocalPayloadOrder += @("admin-only $Directory") }
    function Invoke-DevConfigWebRequest { param($Parameters) throw "The network was used: $($Parameters.Uri)" }
    $global:LocalPayloadRoot = Join-Path $testRoot 'protected'
    $null = New-Item -ItemType Directory -Path $global:LocalPayloadRoot
    $installRoot = Join-Path $testRoot 'install'
    function Invoke-Launcher([string] $Value) {
        $global:LocalPayloadSecurityRan = $false
        $global:LocalPayloadOrder = @()
        Remove-Item -LiteralPath $argumentLog -Force -ErrorAction SilentlyContinue
        $saved = $env:PSModulePath
        try {
            & $launcher -Ref ('a' * 40) -InstallRoot $installRoot -AllowUnsigned -Action Partial -NoWait -PayloadPath $payload -PayloadSha256 $Value
            return ''
        } catch {
            return $_.Exception.Message
        } finally {
            $env:PSModulePath = $saved
        }
    }

    $message = Invoke-Launcher "bootstrap.ps1=$bootstrapDigest,steps/_security.ps1=$tree,tree=$tree"
    Assert-Check ($message -like "*steps/_security.ps1 doesn't match*" -and -not $global:LocalPayloadSecurityRan) "A local security helper that doesn't match never runs: $message"
    Assert-Check ($global:LocalPayloadOrder -contains "admin-only $payload") 'The payload is checked as admin-only first'
    $message = Invoke-Launcher "bootstrap.ps1=$tree,steps/_security.ps1=$securityDigest,tree=$tree"
    Assert-Check ($message -like "*bootstrap.ps1 doesn't match*" -and -not (Test-Path -LiteralPath $argumentLog)) "A local bootstrap.ps1 that doesn't match is never installed or run: $message"
    $value = "bootstrap.ps1=$bootstrapDigest,steps/_security.ps1=$securityDigest,tree=$tree"
    $message = Invoke-Launcher $value
    $childArguments = if (Test-Path -LiteralPath $argumentLog) { (Get-Content -LiteralPath $argumentLog -Raw).Trim() } else { '' }
    Assert-Check (-not $message -and $childArguments -like "*|-PayloadSha256|$value|-PayloadPath|$payload") "With a matching payload the elevated bootstrap runs from it, without the network: $message$childArguments"
    $message = Invoke-Launcher ''
    Assert-Check ($message -like '*needs*' -or -not $message) "An unpinned launcher run reaches the check: $message"
    [IO.File]::WriteAllText((Join-Path $setup 'bootstrap.ps1'), "param([string] `$Ref)`r`nexit 0`r`n")
    $old = Get-FileHash -LiteralPath (Join-Path $setup 'bootstrap.ps1') -Algorithm SHA256
    $message = Invoke-Launcher "bootstrap.ps1=$($old.Hash.ToLowerInvariant()),steps/_security.ps1=$securityDigest,tree=$tree"
    Assert-Check ($message -like '*predates -PayloadPath*' -and -not (Test-Path -LiteralPath $argumentLog)) "A payload bootstrap that predates -PayloadPath is refused before it runs: $message"
    [IO.File]::WriteAllText((Join-Path $setup 'bootstrap.ps1'), $bootstrapText)
    Remove-Item Function:\Assert-CalmOsAdminOnlyTree, Function:\Invoke-DevConfigWebRequest

    # The elevated run: the admin-only check comes before anything is read, and nothing is fetched.
    $main = (Get-BootstrapFunction 'Invoke-CalmOsBootstrap')
    $main = $main.Substring($main.IndexOf('function Save-CalmOsArchive'))
    $local = $main.Substring($main.IndexOf('if ($PayloadPath) {'))
    $local = $local.Substring(0, $local.IndexOf('} else {'))
    Assert-Check ($local.IndexOf('Assert-CalmOsAdminOnlyTree -Directory $PayloadPath') -ge 0 -and
        $local.IndexOf('Assert-CalmOsAdminOnlyTree -Directory $PayloadPath') -lt $local.IndexOf('ReadAllBytes')) 'The elevated run checks the payload before reading the security helper'
    Assert-Check ($local -notmatch 'Invoke-DevConfigWebRequest|Save-CalmOsArchive') 'The elevated run fetches nothing for a local payload'
} finally {
    $env:PSModulePath = $savedModulePath
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
