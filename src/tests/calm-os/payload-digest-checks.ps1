# Checks -PayloadSha256 without changing the machine: the value's format, the tree digest, and that the UAC launcher
# stops before running a download that doesn't match.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
$bootstrapPath = (Resolve-Path (Join-Path $sourceRoot 'bootstrap.ps1')).Path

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
foreach ($name in @('ConvertFrom-CalmOsPayloadSha256', 'Get-CalmOsSha256', 'Assert-CalmOsPayloadSha256', 'Get-CalmOsTreeSha256', 'Get-CalmOsElevationCommand')) {
    . ([scriptblock]::Create((Get-BootstrapFunction $name)))
}

$a = 'a' * 64
$b = 'B' * 64
$c = '0123456789abcdef' * 4
$valid = "bootstrap.ps1=$a,steps/_security.ps1=$b,tree=$c"

# The value
$digests = ConvertFrom-CalmOsPayloadSha256 -Value $valid
Assert-Check ($digests['bootstrap.ps1'] -ceq $a -and $digests['steps/_security.ps1'] -ceq $b.ToLowerInvariant() -and $digests['tree'] -ceq $c) 'A full value parses, with hex lowercased'
$digests = ConvertFrom-CalmOsPayloadSha256 -Value @("tree=$c", " bootstrap.ps1=$a ", "steps/_security.ps1=$b")
Assert-Check ($digests.Count -eq 3) 'An array in any order parses the same'
$digests = ConvertFrom-CalmOsPayloadSha256 -Value "$valid,workloads=$c"
Assert-Check ($digests['workloads'] -ceq $c) 'A workloads digest parses'
foreach ($case in @(
        @{ Value = @("bootstrap.ps1=$a,tree=$c"); Expect = '*no digest for steps/_security.ps1*'; Label = 'A missing digest' },
        @{ Value = @(''); Expect = '*no digest for*'; Label = 'An empty value' },
        @{ Value = @("$valid,dev-config.ps1=$a"); Expect = "*'dev-config.ps1=*' is not a -PayloadSha256 entry*"; Label = 'An unknown name' },
        @{ Value = @("bootstrap.ps1=$($a.Substring(1)),steps/_security.ps1=$b,tree=$c"); Expect = '*is not a -PayloadSha256 entry*'; Label = 'A short digest' },
        @{ Value = @("TREE=$c,bootstrap.ps1=$a,steps/_security.ps1=$b"); Expect = '*is not a -PayloadSha256 entry*'; Label = 'A name in the wrong case' },
        @{ Value = @("$valid,tree=$a"); Expect = '*names tree twice*'; Label = 'A repeated name' },
        @{ Value = @("$valid,"); Expect = "*'' is not a -PayloadSha256 entry*"; Label = 'A trailing comma' }
    )) {
    $message = Get-Failure { ConvertFrom-CalmOsPayloadSha256 -Value $case.Value }
    Assert-Check ($message -like $case.Expect) "$($case.Label) is refused: $message"
}

# Bootstrap refuses a bad value before it resolves -Ref or asks for elevation.
. ([scriptblock]::Create((Get-BootstrapFunction 'Invoke-CalmOsBootstrap')))
$savedModulePath = $env:PSModulePath
foreach ($case in @(
        @{ Arguments = @{ PayloadSha256 = @('') }; Expect = '*no digest for*'; Label = 'An empty -PayloadSha256' },
        @{ Arguments = @{ PayloadSha256 = @('tree=1') }; Expect = '*is not a -PayloadSha256 entry*'; Label = 'A malformed -PayloadSha256' },
        @{ Arguments = @{ PayloadSha256 = @($valid); Scenario = 'cuda' }; Expect = '*no digest for workloads, which -Scenario needs*'; Label = '-Scenario without a workloads digest' },
        # A bad -Ref is checked after -PayloadSha256, so reaching it shows the value was accepted.
        @{ Arguments = @{ PayloadSha256 = @("$valid,workloads=$a"); Scenario = 'cuda'; Ref = 'bad..ref' }; Expect = "*'bad..ref' is not a valid branch*"; Label = '-Scenario with a workloads digest passes the check, and' },
        @{ Arguments = @{ PayloadSha256 = @("$valid,workloads=$a"); Ref = 'bad..ref' }; Expect = "*'bad..ref' is not a valid branch*"; Label = 'A workloads digest without -Scenario passes the check, and' }
    )) {
    $arguments = $case.Arguments
    $message = Get-Failure { Invoke-CalmOsBootstrap @arguments 6>$null }
    Assert-Check ($message -like $case.Expect) "$($case.Label) stops bootstrap: $message"
}
$env:PSModulePath = $savedModulePath

# The tree digest. The expected value comes from an independent sha256sum-style implementation.
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("payload-digest-checks-" + [guid]::NewGuid().ToString('N'))
$tree = Join-Path $testRoot 'tree'
$null = New-Item -ItemType Directory -Path (Join-Path $tree 'sub') -Force
try {
    [IO.File]::WriteAllBytes((Join-Path $tree 'a.txt'), [byte[]][char[]]'a')
    [IO.File]::WriteAllBytes((Join-Path $tree 'B.txt'), [byte[]][char[]]'B')
    [IO.File]::WriteAllBytes((Join-Path $tree 'sub\c.txt'), [byte[]](99, 13, 10))
    [IO.File]::WriteAllBytes((Join-Path $tree 'sub\.hidden'), [byte[]]@())
    (Get-Item -LiteralPath (Join-Path $tree 'sub\.hidden') -Force).Attributes = 'Hidden'
    $expected = '469ec71d91744045046f7dd3b756452fea429a80be7cfd01c519b8e4bc5e9ceb'
    $actual = Get-CalmOsTreeSha256 -Directory $tree
    Assert-Check ($actual -ceq $expected) "The tree digest matches the documented format, hidden files and ordinal order included: $actual"
    Assert-Check ((Get-CalmOsTreeSha256 -Directory "$tree\") -ceq $expected) 'A trailing separator gives the same digest'
    [IO.File]::WriteAllBytes((Join-Path $tree 'sub\c.txt'), [byte[]](99, 10))
    Assert-Check ((Get-CalmOsTreeSha256 -Directory $tree) -cne $expected) 'Changing a line ending changes the digest'
    [IO.File]::WriteAllBytes((Join-Path $tree 'sub\c.txt'), [byte[]](99, 13, 10))
    [IO.File]::WriteAllBytes((Join-Path $tree 'sub\extra.ps1'), [byte[]]@())
    Assert-Check ((Get-CalmOsTreeSha256 -Directory $tree) -cne $expected) 'Adding an empty file changes the digest'
    Assert-Check ((Get-CalmOsSha256 -Bytes ([byte[]][char[]]'abc')) -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') 'Get-CalmOsSha256 is SHA-256 in lowercase hex'
    Assert-Check ((Get-CalmOsSha256 -Bytes ([byte[]]@())) -ceq 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') 'Get-CalmOsSha256 accepts an empty download'
    $message = Get-Failure { Assert-CalmOsPayloadSha256 -Digests @{ tree = $c } -Name 'tree' -Actual $a }
    Assert-Check ($message -like "*tree doesn't match -PayloadSha256 (expected $c, got $a). Setup was not started.") "A mismatch names both digests: $message"

    # The UAC launcher, with downloads served from memory and the security helper replaced by a stub that records it ran.
    $launcherAst = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$launcher'
    }, $true)
    $launcher = $launcherAst.Right.Expression.ScriptBlock.GetScriptBlock()
    $securityText = @'
$global:PayloadCheckSecurityRan = $true
function New-DevConfigProtectedDirectory([string] $Path) {
    $local = Join-Path $global:PayloadCheckRoot (Split-Path -Leaf $Path)
    (New-Item -ItemType Directory -Path $local -Force).FullName
}
function Assert-DevConfigProtectedTree([string] $Directory) { }
'@
    $securityBytes = [Text.UTF8Encoding]::new($false).GetBytes($securityText)
    $global:PayloadCheckContent = $securityText
    $argumentLog = Join-Path $testRoot 'child-arguments.txt'
    $fakeBootstrap = "`$args -join '|' | Set-Content -LiteralPath '$argumentLog'`r`nexit 0`r`n"
    $bootstrapBytes = [Text.UTF8Encoding]::new($false).GetBytes($fakeBootstrap)
    function Invoke-DevConfigWebRequest([hashtable] $Parameters) {
        $global:PayloadCheckRequests += @($Parameters.Uri)
        if ($Parameters.ContainsKey('OutFile')) {
            [IO.File]::WriteAllBytes($Parameters.OutFile, $bootstrapBytes)
            return
        }
        [pscustomobject]@{ Content = $global:PayloadCheckContent; RawContentStream = [IO.MemoryStream]::new($securityBytes) }
    }
    $global:PayloadCheckRoot = Join-Path $testRoot 'protected'
    $null = New-Item -ItemType Directory -Path $global:PayloadCheckRoot
    $installRoot = Join-Path $testRoot 'install'
    $securityDigest = Get-CalmOsSha256 -Bytes $securityBytes
    $bootstrapDigest = Get-CalmOsSha256 -Bytes $bootstrapBytes
    $ref = '0123456789abcdef0123456789abcdef01234567'

    function Invoke-Launcher([string] $Value) {
        $global:PayloadCheckSecurityRan = $false
        $global:PayloadCheckRequests = @()
        $saved = $env:PSModulePath
        try {
            & $launcher -Ref $ref -InstallRoot $installRoot -AllowUnsigned -Action Partial -NoWait -PayloadSha256 $Value
            return ''
        } catch {
            return $_.Exception.Message
        } finally {
            $env:PSModulePath = $saved
        }
    }

    $message = Invoke-Launcher "bootstrap.ps1=$bootstrapDigest,steps/_security.ps1=$a,tree=$c"
    Assert-Check ($message -like "*steps/_security.ps1 doesn't match*" -and -not $global:PayloadCheckSecurityRan) "The launcher stops before running a security helper that doesn't match: $message"
    Assert-Check (@($global:PayloadCheckRequests).Count -eq 1) 'Nothing else is downloaded after the security helper fails'

    $message = Invoke-Launcher "bootstrap.ps1=$a,steps/_security.ps1=$securityDigest,tree=$c"
    Assert-Check ($message -like "*bootstrap.ps1 doesn't match*" -and $global:PayloadCheckSecurityRan) "The launcher stops before installing a bootstrap.ps1 that doesn't match: $message"
    Assert-Check (-not (Test-Path -LiteralPath (Join-Path $installRoot 'bootstrap.ps1')) -and
        @(Get-ChildItem -LiteralPath $global:PayloadCheckRoot -Filter 'CalmOS-bootstrap-*').Count -eq 0) 'Nothing is installed, and the download folder is removed'
    Assert-Check (-not (Test-Path -LiteralPath $argumentLog)) 'No elevated bootstrap runs'

    $value = "bootstrap.ps1=$bootstrapDigest,steps/_security.ps1=$securityDigest,tree=$c"
    # A server that labels the helper as binary gives Content as bytes; a pinned run uses the bytes it checked.
    $global:PayloadCheckContent = $securityBytes
    $message = Invoke-Launcher $value
    $global:PayloadCheckContent = $securityText
    $childArguments = if (Test-Path -LiteralPath $argumentLog) { (Get-Content -LiteralPath $argumentLog -Raw).Trim() } else { '' }
    Assert-Check (-not $message -and $childArguments -like "*|-AllowUnsigned|*|-PayloadSha256|$value") "With matching downloads the elevated bootstrap runs and gets the digests: $message$childArguments"

    $message = Invoke-Launcher ''
    Assert-Check (-not $message) 'Without -PayloadSha256 the launcher runs as before'

    Remove-Item -LiteralPath $argumentLog -Force -ErrorAction SilentlyContinue
    $scenarioValue = "$value,workloads=$a"
    $saved = $env:PSModulePath
    try {
        & $launcher -Ref $ref -InstallRoot $installRoot -AllowUnsigned -Scenario cuda -ElevationErrorPath (Join-Path $testRoot 'error.txt') -PayloadSha256 $scenarioValue
    } finally {
        $env:PSModulePath = $saved
    }
    $childArguments = if (Test-Path -LiteralPath $argumentLog) { (Get-Content -LiteralPath $argumentLog -Raw).Trim() } else { '' }
    Assert-Check ($childArguments -like '*|-Scenario|cuda|*' -and $childArguments -like "*|-PayloadSha256|$scenarioValue") "A scenario's elevated bootstrap gets the workloads digest too: $childArguments"

    # The elevation command carries the value and the helpers the launcher needs; without it the command is unchanged.
    $command = Get-CalmOsElevationCommand -Ref $ref -InstallRoot 'C:\ProgramData\CalmOS' -AllowUnsigned -PayloadSha256 $value
    Assert-Check ($command.Contains("-PayloadSha256 '$value'") -and $command.Contains('function ConvertFrom-CalmOsPayloadSha256 {') -and
        $command.Contains('function Get-CalmOsSha256 {') -and $command.Contains('function Assert-CalmOsPayloadSha256 {')) 'The elevation command passes the digests and the helpers'
    $command = Get-CalmOsElevationCommand -Ref $ref -InstallRoot 'C:\ProgramData\CalmOS' -AllowUnsigned
    Assert-Check (-not $command.Contains('function ConvertFrom-CalmOsPayloadSha256') -and -not $command.Contains(" -PayloadSha256 '")) 'Without -PayloadSha256 the elevation command passes no digests or helpers'
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# The elevated run checks each download before it runs, and the archive before anything is installed from it.
$text = [IO.File]::ReadAllText($bootstrapPath)
$bootstrapFunction = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-CalmOsBootstrap' }, $true).Extent.Text
$mainStart = $bootstrapFunction.IndexOf('function Save-CalmOsArchive')
$main = $bootstrapFunction.Substring($mainStart)
$securityCheck = $main.IndexOf("-Name 'steps/_security.ps1'")
$securityRun = $main.IndexOf('. ([scriptblock]::Create($securityCode))')
$treeCheck = $main.IndexOf("-Name 'tree' -Actual (Get-CalmOsTreeSha256 -Directory `$setupDir)")
$firstInstall = $main.IndexOf('$InstallRoot = New-DevConfigProtectedDirectory')
Assert-Check ($securityCheck -gt 0 -and $securityCheck -lt $securityRun) 'The elevated run checks the security helper before running it'
Assert-Check ($treeCheck -gt $main.IndexOf('Assert-DevConfigProtectedTree -Directory $setupDir') -and $treeCheck -lt $firstInstall) 'The elevated run checks the extracted setup folder after protecting it and before installing anything'
$workloadsCheck = $main.IndexOf("-Name 'workloads' -Actual (Get-CalmOsTreeSha256 -Directory `$workloadsDir)")
$workloadsProtected = $main.IndexOf('Assert-DevConfigProtectedTree -Directory $workloadsDir')
$workloadsRun = $main.IndexOf(". (Join-Path `$workloadsDir '_common\content-hashes.ps1')")
$workloadsCopy = $main.IndexOf('Copy-Item -LiteralPath $workloadsDir -Destination $scenarioRoot')
Assert-Check ($workloadsCheck -gt $workloadsProtected -and $workloadsProtected -gt 0 -and $workloadsCheck -lt $workloadsRun -and $workloadsCheck -lt $workloadsCopy) 'A scenario checks the extracted Workloads folder after protecting it and before running or installing any of it'
$blocks = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.ParamBlockAst] }, $true) |
    Where-Object { $_.Parameters.Name.VariablePath.UserPath -contains 'PlanOnly' })
Assert-Check ($blocks.Count -eq 4 -and @($blocks | Where-Object { $_.Parameters.Name.VariablePath.UserPath -notcontains 'PayloadSha256' }).Count -eq 0) 'Every bootstrap parameter block takes -PayloadSha256'
Assert-Check ($text.Contains('-PayloadSha256 $payloadArgument')) 'The elevation command is built with the checked value'

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
