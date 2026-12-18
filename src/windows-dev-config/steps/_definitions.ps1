<#
.SYNOPSIS
  Reads definitions.json: the declarative source of truth for packages, settings, steps, and workloads.

.DESCRIPTION
  The scripts decide what to install, set, and clean up from ..\definitions.json, and keep only how to do it.
  JSON can't carry an Authenticode signature, so this signed file pins its SHA-256 (CRLF read as LF), and the
  file is refused before parsing when it doesn't match. src/tools/generate-catalog.ps1 rewrites the pin.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigDefinitionsSha256 = '7e8710f36314dd8bc620f5162aadabb055765ebaa131f8412932c4cbbf5a93e4'
$Script:DevConfigDefinitionsMajor = 1
$Script:DevConfigDefinitionsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'definitions.json'
$Script:DevConfigDefinitions = $null

function Get-DevConfigCanonicalSha256 {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    $stream = [IO.MemoryStream]::new()
    try {
        for ($index = 0; $index -lt $Bytes.Length; $index++) {
            if ($Bytes[$index] -eq 13 -and $index + 1 -lt $Bytes.Length -and $Bytes[$index + 1] -eq 10) {
                $stream.WriteByte(10)
                $index++
            } else {
                $stream.WriteByte($Bytes[$index])
            }
        }
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            return ([BitConverter]::ToString($sha.ComputeHash($stream.ToArray()))).Replace('-', '').ToLowerInvariant()
        } finally {
            $sha.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

# Windows PowerShell has no ConvertFrom-Json -AsHashtable; dictionaries keep the file's key order.
function ConvertTo-DevConfigDefinitionValue {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $table = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $table[$property.Name] = ConvertTo-DevConfigDefinitionValue $property.Value }
        return $table
    }
    if ($Value -is [System.Collections.IList] -and $Value -isnot [string]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $list.Add((ConvertTo-DevConfigDefinitionValue $item)) }
        return , $list.ToArray()
    }
    return $Value
}

function Get-DevConfigDefinitions {
    param([string] $Path = $Script:DevConfigDefinitionsPath)
    if ($Script:DevConfigDefinitions -and $Path -eq $Script:DevConfigDefinitionsPath) {
        return $Script:DevConfigDefinitions
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Setup definitions are missing: $Path."
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $actual = Get-DevConfigCanonicalSha256 -Bytes $bytes
    if ($actual -ne $Script:DevConfigDefinitionsSha256) {
        throw "Setup definitions don't match the digest in steps\_definitions.ps1 (expected $Script:DevConfigDefinitionsSha256, got $actual). Setup was not started."
    }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
    $definitions = ConvertTo-DevConfigDefinitionValue (ConvertFrom-Json -InputObject $text)
    $version = [string]$definitions['schemaVersion']
    if ($version -notmatch '^(\d+)\.(\d+)$' -or [int]$Matches[1] -ne $Script:DevConfigDefinitionsMajor) {
        throw "Setup definitions use schemaVersion '$version'; these scripts read major version $Script:DevConfigDefinitionsMajor."
    }
    if ($Path -eq $Script:DevConfigDefinitionsPath) {
        $Script:DevConfigDefinitions = $definitions
    }
    return $definitions
}

# The machine facts conditions name: Windows' native architecture and whether this is a client or server edition.
function Get-DevConfigMachineFact {
    param([Parameter(Mandatory)] [ValidateSet('architecture', 'edition')] [string] $Name)
    if ($Name -eq 'architecture') {
        # PowerShell's process architecture can differ from Windows' native architecture.
        return [string](Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name 'PROCESSOR_ARCHITECTURE')
    }
    $installationType = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name 'InstallationType'
    if ($installationType -eq 'Client') { return 'client' }
    return 'server'
}

function Test-DevConfigCondition {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $When)
    if ($When.Count -ne 1) {
        throw "A condition names exactly one machine fact; got $(@($When.Keys) -join ', ')."
    }
    $fact = @($When.Keys)[0]
    switch ($fact) {
        'default' { return $true }
        'architecture' { return (Get-DevConfigMachineFact -Name 'architecture') -eq $When[$fact] }
        'edition' { return (Get-DevConfigMachineFact -Name 'edition') -eq $When[$fact] }
        default { throw "Unknown condition '$fact' in setup definitions." }
    }
}

# A value that may be { oneOf: [ { when, value } ] }: the first alternative whose condition matches.
function Resolve-DevConfigAlternative {
    param([AllowNull()] $Value, [string] $What = 'value')
    if ($Value -isnot [System.Collections.IDictionary] -or -not $Value.Contains('oneOf')) {
        return $Value
    }
    foreach ($alternative in @($Value['oneOf'])) {
        if (Test-DevConfigCondition -When $alternative['when']) { return $alternative['value'] }
    }
    throw "No alternative of $What applies to this machine."
}

function Get-DevConfigPhaseDefinition {
    param([Parameter(Mandatory)] [string] $Id)
    $phase = @((Get-DevConfigDefinitions)['phases'] | Where-Object { $_['id'] -eq $Id })
    if ($phase.Count -ne 1) {
        throw "Phase '$Id' isn't in the setup definitions."
    }
    return $phase[0]
}

function Test-DevConfigItemAction {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Item, [string] $Action = $Script:DevConfigAction)
    return @($Item['actions']) -contains $Action
}

function ConvertTo-DevConfigStepScope {
    param([Parameter(Mandatory)] [string] $Scope)
    switch ($Scope) {
        'machine' { return 'Machine' }
        'user' { return 'User' }
        default { throw "Unknown scope '$Scope' in setup definitions." }
    }
}

# The phase of a split run (Machine or User) that runs a plan entry's code: its step item's or package operation's
# scope, or its package's install.scope. Machine when none is declared.
function Get-DevConfigPlanEntryScope {
    param([Parameter(Mandatory)] $Entry)
    $record = switch ($Entry.Kind) {
        'package' { $Entry.Package['install'] }
        default { $Entry.Item }
    }
    if ($record -and $record.Contains('scope')) {
        return ConvertTo-DevConfigStepScope -Scope $record['scope']
    }
    return 'Machine'
}

# Registry setting hashtable, as New-DevConfigRegistryStep takes it, for a definitions item.
function ConvertTo-DevConfigRegistrySetting {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Item)
    $registry = $Item['registry']
    $type = [string]$registry['type']
    $setting = @{ Name = $Item['name']; KeyPath = $registry['keyPath']; ValueName = $registry['valueName']; Type = $type }
    if ($Item.Contains('description')) { $setting.Description = $Item['description'] }
    if ($Item.Contains('bestEffort') -and $Item['bestEffort']) { $setting.BestEffort = $true }
    if ($registry.Contains('policy') -and $registry['policy'] -eq 'machine') { $setting.Policy = 'Machine' }
    if ($Item.Contains('scope')) { $setting.Scope = ConvertTo-DevConfigStepScope -Scope $Item['scope'] }
    foreach ($key in 'value', 'resetValue') {
        if (-not $registry.Contains($key)) { continue }
        $value = $registry[$key]
        if ($type -eq 'Binary') {
            $value = [byte[]]@(([string]$value -split ' ' | Where-Object { $_ }) | ForEach-Object { [Convert]::ToByte($_, 16) })
        }
        $setting[$(if ($key -eq 'value') { 'Value' } else { 'ResetValue' })] = $value
    }
    return $setting
}

# The registry settings a step applies itself (its definitions item's settings), keyed by name.
function Get-DevConfigStepSettings {
    param([Parameter(Mandatory)] [string] $Phase, [Parameter(Mandatory)] [string] $Step)
    $item = @((Get-DevConfigPhaseDefinition -Id $Phase)['items'] | Where-Object { $_['name'] -eq $Step })
    if ($item.Count -ne 1) { throw "Step '$Phase/$Step' isn't in the setup definitions." }
    return @(foreach ($setting in @($item[0]['settings'])) {
            $item = [ordered]@{ name = $setting['name']; registry = $setting['registry'] }
            if ($setting.Contains('description')) { $item.description = $setting['description'] }
            ConvertTo-DevConfigRegistrySetting -Item $item
        })
}

function Test-DevConfigInstallAction {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Item)
    return @(@($Item['actions']) | Where-Object { $_ -ne 'Uninstall' }).Count -gt 0
}

function Test-DevConfigDefinedFlag {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Record, [Parameter(Mandatory)] [string] $Name)
    return [bool]($Record.Contains($Name) -and $Record[$Name])
}

# The winget id a package installs on this machine: the first alternative whose condition matches.
function Resolve-DevConfigPackageId {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Package)
    foreach ($alternative in @($Package['ids'])) {
        if (Test-DevConfigCondition -When $alternative['when']) { return [string]$alternative['id'] }
    }
    throw "Package $($Package['name']) has no winget id for this machine ($(Get-DevConfigMachineFact -Name 'architecture'))."
}

# -Skip ids that leave a package out, with its operations, settings, and cleanup: its own id, its winget id, and
# any others it lists.
function Get-DevConfigPackageSkipIds {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Package)
    return @(@("packages/$($Package['name'])", (Resolve-DevConfigPackageId -Package $Package)) + @($Package['skipIds'] | Where-Object { $_ }) | Select-Object -Unique)
}

function Get-DevConfigPackageDefinitions {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Name)
    $duplicates = @($Name | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($duplicates.Count -gt 0) {
        throw "Packages listed more than once: $($duplicates -join ', ')."
    }
    $records = @((Get-DevConfigDefinitions)['packages'])
    foreach ($packageName in $Name) {
        $match = @($records | Where-Object { $_['name'] -eq $packageName })
        if ($match.Count -ne 1) {
            throw "Package '$packageName' is not in the packages in definitions.json."
        }
        $match[0]
    }
}

function New-DevConfigPlanEntry {
    param(
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [ValidateSet('registry', 'step', 'setting', 'package', 'operation', 'package-setting')] [string] $Kind,
        [Parameter(Mandatory)] [bool] $Uninstall,
        [System.Collections.IDictionary] $Item,
        [System.Collections.IDictionary] $Setting,
        [System.Collections.IDictionary] $Package
    )
    $record = if ($Setting) { $Setting } else { $Item }
    $description = $null
    if ($record -and $Kind -in @('step', 'operation')) {
        $description = if ($Uninstall) { $record['uninstallDescription'] } else { $record['description'] }
    }
    [pscustomobject]@{
        Id          = "$Phase/$Name"
        Name        = $Name
        Kind        = $Kind
        Uninstall   = $Uninstall
        Item        = $Item
        Setting     = $Setting
        Package     = $Package
        Description = $description
        # Every cleanup is best-effort, so one that fails leaves the rest of Uninstall running.
        BestEffort  = $Uninstall -or ($record -and (Test-DevConfigDefinedFlag -Record $record -Name 'bestEffort'))
    }
}

# The ordered operations a phase runs for an action, from definitions.json alone. Setup runs a phase's items in the
# order they're listed; Uninstall undoes them in reverse. A step item's settings are reset on Uninstall before the
# step's own cleanup, which runs when the item has an uninstallDescription. The packages phase runs each package the
# workload lists, then its operations and settings; Uninstall resets those first, then removes the packages in
# uninstall.order. Every entry keeps one id, <phase>/<name>, for every action.
function Get-DevConfigPhasePlan {
    param(
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action,
        [AllowEmptyCollection()] [string[]] $Packages = @(),
        # A workload's step names; only these items (and their settings) run.
        [AllowEmptyCollection()] [string[]] $Steps = @()
    )
    $definition = Get-DevConfigPhaseDefinition -Id $Phase
    $uninstall = $Action -eq 'Uninstall'
    if ($definition['input'] -eq 'packages') {
        if (@($Steps).Count -gt 0) { throw 'A workload names the packages it installs, not packages steps.' }
        $records = @(Get-DevConfigPackageDefinitions -Name $Packages)
        if (-not $uninstall) {
            foreach ($package in $records) {
                New-DevConfigPlanEntry -Phase $Phase -Name $package['name'] -Kind 'package' -Uninstall $false -Package $package
                foreach ($operation in @($package['operations'] | Where-Object { $_ })) {
                    if (Test-DevConfigItemAction -Item $operation -Action $Action) {
                        New-DevConfigPlanEntry -Phase $Phase -Name $operation['name'] -Kind 'operation' -Uninstall $false -Item $operation -Package $package
                    }
                }
                foreach ($setting in @($package['settings'] | Where-Object { $_ })) {
                    if (Test-DevConfigItemAction -Item $setting -Action $Action) {
                        New-DevConfigPlanEntry -Phase $Phase -Name $setting['name'] -Kind 'package-setting' -Uninstall $false -Setting $setting -Package $package
                    }
                }
            }
            return
        }
        foreach ($package in $records) {
            $extras = @(@($package['operations'] | Where-Object { $_ }) | ForEach-Object { @{ Kind = 'operation'; Record = $_ } }) +
                @(@($package['settings'] | Where-Object { $_ }) | ForEach-Object { @{ Kind = 'package-setting'; Record = $_ } })
            [array]::Reverse($extras)
            foreach ($extra in $extras) {
                if (-not (Test-DevConfigItemAction -Item $extra.Record -Action $Action)) { continue }
                if ($extra.Kind -eq 'operation') {
                    New-DevConfigPlanEntry -Phase $Phase -Name $extra.Record['name'] -Kind 'operation' -Uninstall $true -Item $extra.Record -Package $package
                } else {
                    New-DevConfigPlanEntry -Phase $Phase -Name $extra.Record['name'] -Kind 'package-setting' -Uninstall $true -Setting $extra.Record -Package $package
                }
            }
        }
        $removed = @($records | Where-Object { -not (Test-DevConfigDefinedFlag -Record $_['uninstall'] -Name 'keep') })
        # Packages that share an order keep the workload's order (Windows PowerShell's Sort-Object isn't stable).
        $indexed = for ($index = 0; $index -lt $removed.Count; $index++) {
            $order = if ($removed[$index]['uninstall'].Contains('order')) { [int]$removed[$index]['uninstall']['order'] } else { 0 }
            [pscustomobject]@{ Order = $order; Index = $index; Package = $removed[$index] }
        }
        foreach ($package in @($indexed | Sort-Object Order, Index | ForEach-Object { $_.Package })) {
            New-DevConfigPlanEntry -Phase $Phase -Name $package['name'] -Kind 'package' -Uninstall $true -Package $package
        }
        return
    }

    $items = @($definition['items'] | Where-Object { $_ })
    $names = @($items | ForEach-Object { $_['name'] })
    $unknown = @($Steps | Where-Object { $names -notcontains $_ })
    if ($unknown.Count -gt 0) {
        throw "The $Phase phase has no item named $($unknown -join ', '). Its items are $($names -join ', ')."
    }
    if ($uninstall) { [array]::Reverse($items) }
    foreach ($item in $items) {
        if (@($Steps).Count -gt 0 -and $Steps -notcontains $item['name']) { continue }
        if (-not (Test-DevConfigItemAction -Item $item -Action $Action)) { continue }
        if ($item['kind'] -eq 'registry') {
            New-DevConfigPlanEntry -Phase $Phase -Name $item['name'] -Kind 'registry' -Uninstall $uninstall -Item $item
            continue
        }
        if (-not $uninstall) {
            New-DevConfigPlanEntry -Phase $Phase -Name $item['name'] -Kind 'step' -Uninstall $false -Item $item
            continue
        }
        $settings = @($item['settings'] | Where-Object { $_ })
        [array]::Reverse($settings)
        foreach ($setting in $settings) {
            New-DevConfigPlanEntry -Phase $Phase -Name $setting['name'] -Kind 'setting' -Uninstall $true -Item $item -Setting $setting
        }
        if ($item.Contains('uninstallDescription')) {
            New-DevConfigPlanEntry -Phase $Phase -Name $item['name'] -Kind 'step' -Uninstall $true -Item $item
        }
    }
}

# The implementations a phase must register: one per step item and package operation, with a setup side for setup
# actions and a cleanup side when the definitions describe one; one per package, with a cleanup side unless it's kept.
function Get-DevConfigPhaseImplementationShape {
    param([Parameter(Mandatory)] [string] $Phase, [AllowEmptyCollection()] [string[]] $Packages = @())
    $definition = Get-DevConfigPhaseDefinition -Id $Phase
    $shape = [ordered]@{}
    if ($definition['input'] -eq 'packages') {
        foreach ($package in @(Get-DevConfigPackageDefinitions -Name $Packages)) {
            $shape[$package['name']] = @{ Install = $true; Uninstall = -not (Test-DevConfigDefinedFlag -Record $package['uninstall'] -Name 'keep') }
            foreach ($operation in @($package['operations'] | Where-Object { $_ })) {
                $shape[$operation['name']] = @{ Install = (Test-DevConfigInstallAction -Item $operation); Uninstall = $operation.Contains('uninstallDescription') }
            }
        }
        return $shape
    }
    foreach ($item in @($definition['items'] | Where-Object { $_ -and $_['kind'] -eq 'step' })) {
        $shape[$item['name']] = @{ Install = (Test-DevConfigInstallAction -Item $item); Uninstall = $item.Contains('uninstallDescription') }
    }
    return $shape
}

# Builds the steps for the current phase and action: the definitions decide which operations run and in what order;
# the phase supplies how. A phase that implements something the definitions don't declare, or leaves out something
# they do, fails before any step runs.
function Resolve-DevConfigPlanSteps {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Operations,
        [AllowEmptyCollection()] [string[]] $Packages = @()
    )
    $phase = $Script:DevConfigPhaseName
    $implementations = @{}
    foreach ($operation in $Operations) {
        if (-not $operation.PSObject.Properties['IsDevConfigOperation']) {
            throw "The $phase phase passed a step that isn't an operation; build it with New-DevConfigOperation."
        }
        if ($implementations.ContainsKey($operation.Name)) {
            throw "The $phase phase implements $($operation.Name) more than once."
        }
        $implementations[$operation.Name] = $operation
    }
    $shape = Get-DevConfigPhaseImplementationShape -Phase $phase -Packages $Packages
    $problems = @()
    foreach ($name in $implementations.Keys) {
        if (-not $shape.Contains($name)) { $problems += "implements $name, which the definitions don't declare" }
    }
    foreach ($name in $shape.Keys) {
        $implementation = $implementations[$name]
        foreach ($side in 'Install', 'Uninstall') {
            $has = $implementation -and $null -ne $implementation.$side
            if ($shape[$name][$side] -and -not $has) { $problems += "doesn't implement the $($side.ToLowerInvariant()) side of $name, which the definitions declare" }
            if ($has -and -not $shape[$name][$side]) { $problems += "implements an $($side.ToLowerInvariant()) side of $name, which the definitions don't declare" }
        }
    }
    if ($problems.Count -gt 0) {
        throw "The $phase phase $($problems -join '; '). Update definitions.json or the phase."
    }

    $keepDescription = [bool](Get-DevConfigPhaseDefinition -Id $phase)['input']
    foreach ($entry in @(Get-DevConfigPhasePlan -Phase $phase -Action $Script:DevConfigAction -Packages $Packages -Steps @($Script:DevConfigPhaseSteps | Where-Object { $_ }))) {
        $step = switch ($entry.Kind) {
            'registry' {
                New-DevConfigRegistryStep -Setting (ConvertTo-DevConfigRegistrySetting -Item $entry.Item) -Reset:$entry.Uninstall
            }
            'setting' {
                New-DevConfigRegistryStep -Setting (ConvertTo-DevConfigRegistrySetting -Item $entry.Setting) -Reset `
                    -SkipIds @($entry.Id, "$phase/$($entry.Item['name'])")
            }
            'package-setting' {
                New-DevConfigRegistryStep -Setting (ConvertTo-DevConfigRegistrySetting -Item $entry.Setting) -Reset:$entry.Uninstall `
                    -SkipIds (@($entry.Id) + (Get-DevConfigPackageSkipIds -Package $entry.Package))
            }
            default {
                $implementation = $implementations[$entry.Name]
                $built = if ($entry.Uninstall) { $implementation.Uninstall } else { $implementation.Install }
                if ($entry.Kind -eq 'package') {
                    $built.SkipIds = @(@($built.SkipIds) + (Get-DevConfigPackageSkipIds -Package $entry.Package) | Select-Object -Unique)
                } elseif ($entry.Kind -eq 'operation') {
                    $built.SkipIds = @(@($built.SkipIds) + (Get-DevConfigPackageSkipIds -Package $entry.Package) | Select-Object -Unique)
                }
                if ($entry.Description -and -not ($keepDescription -and $entry.Kind -eq 'step')) { $built.Description = $entry.Description }
                $built.Scope = Get-DevConfigPlanEntryScope -Entry $entry
                $built
            }
        }
        $step.Name = $entry.Name
        if ($entry.Kind -ne 'package') { $step.BestEffort = [bool]$entry.BestEffort }
        $step | Add-Member -NotePropertyName 'PlanId' -NotePropertyValue $entry.Id -Force
        $step
    }
}
