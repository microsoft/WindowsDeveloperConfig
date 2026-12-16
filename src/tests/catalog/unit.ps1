#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$generator = Join-Path $repoRoot 'src\tools\generate-catalog.ps1'
$schemaPath = Join-Path $repoRoot 'catalog\catalog.schema.json'
$catalogPath = Join-Path $repoRoot 'catalog\windows-dev-config.catalog.json'
$catalogText = [IO.File]::ReadAllText($catalogPath)
$catalog = $catalogText | ConvertFrom-Json -AsHashtable

function Test-CatalogSchema([string] $Json) {
    Test-Json -Json $Json -SchemaFile $schemaPath -ErrorAction SilentlyContinue
}

function Edit-Catalog([scriptblock] $Change) {
    $copy = $catalogText | ConvertFrom-Json -AsHashtable
    & $Change $copy
    $copy | ConvertTo-Json -Depth 32
}

$scratch = Join-Path ([IO.Path]::GetTempPath()) "catalog-unit-$PID"
$null = New-Item -ItemType Directory -Path $scratch -Force
try {
    # The committed catalog is current and valid.
    & $generator -Check 3>$null 6>$null
    Assert-True (Test-CatalogSchema $catalogText) 'committed catalog matches the schema'
    Assert-True (-not $catalogText.Contains("`r")) 'committed catalog uses LF line endings'
    $shaLine = [IO.File]::ReadAllText("$catalogPath.sha256")
    $actualSha = (Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-Equal $shaLine "$actualSha  windows-dev-config.catalog.json`n" 'committed .sha256 is the sha256sum line for the catalog bytes'

    # The IDs Dev Config binds stay stable.
    $itemIds = @($catalog.tweaks.id) + @($catalog.steps.id) + @($catalog.uninstallSteps.id)
    foreach ($id in 'registry-system/Sudo', 'registry-explorer/ShowFileExtensions', 'terminal/Ps7DefaultProfile',
        'wsl/WslUbuntu', 'packages/PowerToysAOT', 'prerequisites/PowerShell7', 'terminal/TerminalReset',
        'registry-taskbar-search/QuietHoursProfile', 'fonts/CascadiaDefaultFont') {
        Assert-True ($itemIds -contains $id) "catalog has item $id"
    }
    Assert-Equal (@($itemIds | Select-Object -Unique).Count) $itemIds.Count 'item ids are unique'
    Assert-True (@($catalog.packages.id) -contains 'Microsoft.PowerShell') 'catalog has package Microsoft.PowerShell'
    $vcRedist = $catalog.packages | Where-Object { $_.name -eq 'VCRedist' }
    Assert-Equal @($vcRedist.ids).Count 2 'VCRedist lists its per-architecture ids'
    Assert-Equal (@($vcRedist.ids | ForEach-Object { $_.when.architecture }) -join ',') 'AMD64,ARM64' 'VCRedist ids carry architecture conditions'
    $winuiRule = @(($catalog.workloads | Where-Object { $_.id -eq 'winui' }).minimumOSVersionRule.oneOf)
    Assert-Equal $winuiRule[0].when.edition 'client' 'the WinUI client OS minimum is an edition condition, not script text'
    Assert-True ($winuiRule[1].when.default -eq $true) 'the branch after it is the explicit default'
    Assert-Equal $catalog.bootstrap.parameters.Workload.pattern '^[a-z0-9]+(-[a-z0-9]+)*$' 'Workload carries its ValidatePattern'
    $scenarioParam = $catalog.bootstrap.parameters.Scenario
    Assert-True ($scenarioParam.values -ccontains $scenarioParam.default) 'Scenario default ("" = no scenario) is one of its values'
    Assert-True ($catalog.bootstrap.url.Contains('/{commit}/')) 'bootstrap url uses the commit placeholder'

    # An unsupported or invalid catalog fails closed.
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.schemaVersion = 2 }))) 'schemaVersion 2 is rejected'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.surprise = $true }))) 'unknown property is rejected'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.tweaks[0].Remove('keyPath') }))) 'tweak without keyPath is rejected'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.commands.Partial.arguments['Ref'] = 'main' }))) 'catalog arguments never carry -Ref'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.packages[0].ids[0].when = '$isClient' }))) 'a condition that is script text is rejected'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.packages[0].ids[0].when = @{ architecture = 'x86' } }))) 'an architecture outside the enum is rejected'
    Assert-True (-not (Test-CatalogSchema (Edit-Catalog { param($c) $c.packages[0].ids[0].when = @{ architecture = 'ARM64'; edition = 'client' } }))) 'a condition names exactly one fact'

    $stale = Join-Path $scratch 'stale.json'
    [IO.File]::WriteAllText($stale, $catalogText.Replace('"Enable Sudo in inline mode"', '"Enable Sudo"'))
    Assert-ThrowsLike { & $generator -Check -OutFile $stale 3>$null 6>$null } '*is out of date with the signed scripts*' 'an edited catalog fails -Check'
    [IO.File]::WriteAllText($stale, $catalogText.Replace('"schemaVersion": 1', '"schemaVersion": 2'))
    Assert-ThrowsLike { & $generator -Check -OutFile $stale 3>$null 6>$null } "*doesn't match*" 'an unsupported schemaVersion fails -Check'
    [IO.File]::WriteAllText($stale, $catalogText)
    [IO.File]::WriteAllText("$stale.sha256", $shaLine.Replace($actualSha, '0' * 64))
    Assert-ThrowsLike { & $generator -Check -OutFile $stale 3>$null 6>$null } "*.sha256 is missing or doesn't match*" 'a wrong checksum fails -Check'

    # Scripts the generator can't read as data fail generation instead of being guessed.
    $tree = Join-Path $scratch 'tree'
    $null = New-Item -ItemType Directory -Path $tree
    Copy-Item -LiteralPath (Join-Path $repoRoot 'windows-dev-config'), (Join-Path $repoRoot 'Workloads') -Destination $tree -Recurse
    $out = Join-Path $scratch 'out.json'
    $cases = @(
        @{ File = 'windows-dev-config\steps\registry-system.ps1'; From = '(?m)^(\s+Value\s+=\s+)1\s*$'; To = '${1}(Get-Random)'; Name = 'a computed registry value' }
        @{ File = 'Workloads\go\setup.ps1'; From = '-Workload go '; To = '-Workload Go_Lang '; Name = 'a workload id the bootstrap rejects' }
        @{ File = 'Workloads\go\setup.ps1'; From = '-Action Full'; To = '-Action Full -Bogus 1'; Name = 'an argument the bootstrap lacks' }
        @{ File = 'Workloads\cuda\setup.ps1'; From = '-Scenario cuda'; To = '-Scenario cuda -Action Full'; Name = 'an argument combination the bootstrap rejects' }
        @{ File = 'windows-dev-config\workloads\devconfig.ps1'; From = '(?m)^\$phases = @\('; To = "if (Get-Random) { `$`$phases = @() }`r`n`$`$phases = @("; Name = 'an unresolved condition that changes the phases' }
        @{ File = 'windows-dev-config\workloads\winui.ps1'; From = "-Name 'InstallationType'"; To = "-Name 'EditionID'"; Name = 'a condition with no machine-fact mapping' }
    )
    foreach ($case in $cases) {
        $path = Join-Path $tree $case.File
        $original = [IO.File]::ReadAllText($path)
        $changed = if ($case.From.StartsWith('(?m)')) { [regex]::new($case.From).Replace($original, $case.To, 1) } else { $original.Replace($case.From, $case.To) }
        Assert-True ($changed -ne $original) "test setup changed $($case.File)"
        [IO.File]::WriteAllText($path, $changed)
        try {
            Assert-ThrowsLike { & $generator -RepoRoot $tree -OutFile $out 3>$null 6>$null } '*Catalog generation failed*' "$($case.Name) fails generation"
        } finally {
            [IO.File]::WriteAllText($path, $original)
        }
    }
    Assert-True (-not (Test-Path -LiteralPath $out)) 'failed generation writes nothing'

    # Conditions are machine facts, so renaming the script variable that holds one doesn't change the catalog.
    $winuiPath = Join-Path $tree 'windows-dev-config\workloads\winui.ps1'
    $winuiText = [IO.File]::ReadAllText($winuiPath)
    Assert-True ($winuiText.Contains('$isClient')) 'test setup found $isClient in winui.ps1'
    [IO.File]::WriteAllText($winuiPath, $winuiText.Replace('$isClient', '$onDesktop'))
    & $generator -RepoRoot $tree -OutFile $out 3>$null 6>$null
    Assert-Equal ([IO.File]::ReadAllText($out)) $catalogText 'renaming a condition variable leaves the catalog unchanged'
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "UNIT_OK: catalog ($script:AssertionCount assertions)"
