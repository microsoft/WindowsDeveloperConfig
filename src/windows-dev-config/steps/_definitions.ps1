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

$Script:DevConfigDefinitionsSha256 = '09ffd61af408d47135e6abc6a737ee68f418f8dc8b593132334603cd7b68d572'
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

# Registry setting hashtable, as New-DevConfigRegistryStep takes it, for a definitions item.
function ConvertTo-DevConfigRegistrySetting {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Item)
    $registry = $Item['registry']
    $type = [string]$registry['type']
    $setting = @{ Name = $Item['name']; KeyPath = $registry['keyPath']; ValueName = $registry['valueName']; Type = $type }
    if ($Item.Contains('description')) { $setting.Description = $Item['description'] }
    if ($Item.Contains('bestEffort') -and $Item['bestEffort']) { $setting.BestEffort = $true }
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
            ConvertTo-DevConfigRegistrySetting -Item ([ordered]@{ name = $setting['name']; registry = $setting['registry'] })
        })
}

# Steps for every registry item of a phase that runs for the current action: applied, or reset on Uninstall.
function New-DevConfigDefinedRegistrySteps {
    param([string] $Phase = $Script:DevConfigPhaseName)
    foreach ($item in @((Get-DevConfigPhaseDefinition -Id $Phase)['items'])) {
        if ($item['kind'] -ne 'registry' -or -not (Test-DevConfigItemAction -Item $item)) { continue }
        $step = New-DevConfigRegistryStep -Setting (ConvertTo-DevConfigRegistrySetting -Item $item) -Reset:($Script:DevConfigAction -eq 'Uninstall')
        $step | Add-Member -NotePropertyName 'Defined' -NotePropertyValue $true
        $step
    }
}

# A phase must build exactly the code steps its definitions list for this kind of run (install or Uninstall); the
# definitions then pick which of them run for the current action and set their description.
function Select-DevConfigDefinedSteps {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Steps)
    if (-not $Script:DevConfigPhaseName -or -not (Test-Path -LiteralPath $Script:DevConfigDefinitionsPath -PathType Leaf)) {
        return $Steps
    }
    $phase = Get-DevConfigPhaseDefinition -Id $Script:DevConfigPhaseName
    if (-not $phase.Contains('items')) {
        return $Steps
    }
    $uninstall = $Script:DevConfigAction -eq 'Uninstall'
    $codeItems = @($phase['items'] | Where-Object { $_['kind'] -eq 'step' })
    $expected = @($codeItems | Where-Object {
            $actions = @($_['actions'])
            if ($uninstall) { $actions -contains 'Uninstall' } else { @($actions | Where-Object { $_ -ne 'Uninstall' }).Count -gt 0 }
        })
    # Settings a step applies itself are reset on Uninstall by registry steps named <setting>Reset.
    $resets = @($codeItems | ForEach-Object { @($_['settings']) | Where-Object { $_ } | ForEach-Object { "$($_['name'])Reset" } })
    $built = @($Steps | Where-Object { -not $_.PSObject.Properties['Defined'] })
    $builtNames = @($built | ForEach-Object { $_.Name })
    $unknown = @($builtNames | Where-Object { @($expected | ForEach-Object { $_['name'] }) -notcontains $_ -and -not ($uninstall -and $resets -contains $_) })
    $missing = @($expected | ForEach-Object { $_['name'] } | Where-Object { $builtNames -notcontains $_ })
    if ($unknown.Count -gt 0 -or $missing.Count -gt 0) {
        $detail = @()
        if ($unknown.Count -gt 0) { $detail += "builds $($unknown -join ', '), which the definitions don't list" }
        if ($missing.Count -gt 0) { $detail += "doesn't build $($missing -join ', '), which the definitions list" }
        throw "The $Script:DevConfigPhaseName phase $($detail -join ', and '). Update definitions.json or the phase."
    }
    $selected = foreach ($step in $Steps) {
        if ($step.PSObject.Properties['Defined']) { $step; continue }
        $item = @($expected | Where-Object { $_['name'] -eq $step.Name })
        if ($item.Count -eq 0) { $step; continue }
        if (-not (Test-DevConfigItemAction -Item $item[0])) { continue }
        $step.Description = $item[0]['description']
        $step.BestEffort = [bool]($item[0].Contains('bestEffort') -and $item[0]['bestEffort'])
        $step
    }
    return $selected
}
