<#
.SYNOPSIS
  Shared registry read/write helpers used by every registry-based phase.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Convert-DevConfigRegistryPath {
    param(
        [Parameter(Mandatory)] [string] $KeyPath
    )
    # Source data omits the drive colon required by the registry PowerShell provider.
    return $KeyPath -replace '^(HKCU|HKLM|HKCR|HKU|HKCC)\\', '$1:\'
}

function Test-DevConfigRegistryValue {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [Parameter(Mandatory)] $Value
    )
    $psPath  = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    $current = Get-ItemProperty -Path $psPath -Name $ValueName -ErrorAction SilentlyContinue
    if (-not $current) {
        return $false
    }
    $prop = $current.PSObject.Properties[$ValueName]
    if ($Value -is [byte[]]) {
        return ($prop) -and ($prop.Value -is [byte[]]) -and
            ([BitConverter]::ToString($prop.Value) -eq [BitConverter]::ToString($Value))
    }
    return ($prop) -and ($prop.Value -eq $Value)
}

function Set-DevConfigRegistryValue {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [Parameter(Mandatory)] $Value,
        [string] $Type = 'DWord'
    )
    $psPath = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    try {
        if (-not (Test-Path -LiteralPath $psPath)) {
            New-Item -Path $psPath -Force | Out-Null
        }
        New-ItemProperty -Path $psPath -Name $ValueName -Value $Value -PropertyType $Type -Force | Out-Null
    } catch [System.UnauthorizedAccessException] {
        throw [System.UnauthorizedAccessException]::new(
            "Windows blocked changing $psPath\$ValueName. Administrator access or Windows policy may restrict this setting.",
            $_.Exception)
    }
}

function Test-DevConfigRegistryValueAbsent {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName
    )
    $path = Convert-DevConfigRegistryPath -KeyPath $KeyPath
    if (-not (Test-Path -LiteralPath $path)) {
        return $true
    }
    return (Get-Item -LiteralPath $path).GetValueNames() -notcontains $ValueName
}

# Machine policies written to the local Group Policy store, so gpedit shows them and a Group Policy refresh
# keeps them, instead of a bare registry value the next refresh can overwrite.
$Script:DevConfigMachinePolicyPath = Join-Path $env:SystemRoot 'System32\GroupPolicy\Machine\Registry.pol'
$Script:DevConfigGroupPolicyIniPath = Join-Path $env:SystemRoot 'System32\GroupPolicy\gpt.ini'
# The Registry client-side extension and the Administrative Templates tool, as gpedit records them.
$Script:DevConfigRegistryPolicyExtension = '[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{0F6B957D-509E-11D1-A7CC-0000F87571E3}]'

# Registry.pol (PReg v1): a header, then [key;value;type;size;data] records in UTF-16LE. Anything else, including
# text that isn't valid UTF-16, is refused, so a file setup can't read is never rewritten.
function ConvertFrom-DevConfigPolicyBytes {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [byte[]] $Bytes,
        [Parameter(Mandatory)] [string] $Path
    )
    $entries = [Collections.Generic.List[object]]::new()
    # An empty file holds no policies, so there is nothing to lose.
    if ($Bytes.Length -eq 0) {
        return $entries.ToArray()
    }
    $broken = "$Path isn't a Group Policy registry file setup can read, so it was left as it is."
    if ($Bytes.Length -lt 8 -or [Text.Encoding]::ASCII.GetString($Bytes, 0, 4) -ne 'PReg' -or [BitConverter]::ToUInt32($Bytes, 4) -ne 1) {
        throw $broken
    }
    $unicode = [Text.UnicodeEncoding]::new($false, $false, $true)
    $state = @{ Position = 8 }
    $need = { param([long] $Count) if ($state.Position + $Count -gt $Bytes.Length) { throw $broken } }
    $expect = {
        param([char] $Char)
        & $need 2
        if ([char][BitConverter]::ToUInt16($Bytes, $state.Position) -ne $Char) { throw $broken }
        $state.Position += 2
    }
    $readString = {
        $start = $state.Position
        while ($true) {
            & $need 2
            if ([BitConverter]::ToUInt16($Bytes, $state.Position) -eq 0) { break }
            $state.Position += 2
        }
        try {
            $text = $unicode.GetString($Bytes, $start, $state.Position - $start)
        } catch {
            throw $broken
        }
        $state.Position += 2
        $text
    }
    $readUInt32 = {
        & $need 4
        $number = [BitConverter]::ToUInt32($Bytes, $state.Position)
        $state.Position += 4
        $number
    }
    while ($state.Position -lt $Bytes.Length) {
        & $expect '['
        $key = & $readString
        & $expect ';'
        $valueName = & $readString
        & $expect ';'
        $type = & $readUInt32
        & $expect ';'
        $size = & $readUInt32
        & $expect ';'
        & $need $size
        $data = [byte[]]::new($size)
        [Array]::Copy($Bytes, $state.Position, $data, 0, $size)
        $state.Position += $size
        & $expect ']'
        $entries.Add([pscustomobject]@{ Key = $key; ValueName = $valueName; Type = $type; Data = $data })
    }
    return $entries.ToArray()
}

function Read-DevConfigPolicyFile {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return @()
    }
    return ConvertFrom-DevConfigPolicyBytes -Bytes ([IO.File]::ReadAllBytes($Path)) -Path $Path
}

function ConvertTo-DevConfigPolicyBytes {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries
    )
    $unicode = [Text.UnicodeEncoding]::new($false, $false, $true)
    $stream = [IO.MemoryStream]::new()
    $write = { param([byte[]] $Chunk) $stream.Write($Chunk, 0, $Chunk.Length) }
    & $write ([Text.Encoding]::ASCII.GetBytes('PReg'))
    & $write ([BitConverter]::GetBytes([uint32]1))
    foreach ($entry in $Entries) {
        & $write ($unicode.GetBytes("[$($entry.Key)`0;$($entry.ValueName)`0;"))
        & $write ([BitConverter]::GetBytes([uint32]$entry.Type))
        & $write ($unicode.GetBytes(';'))
        & $write ([BitConverter]::GetBytes([uint32]$entry.Data.Length))
        & $write ($unicode.GetBytes(';'))
        & $write ([byte[]]$entry.Data)
        & $write ($unicode.GetBytes(']'))
    }
    return , $stream.ToArray()
}

# Writes beside the target and swaps it in with a backup, so a failed swap never leaves the target missing.
# -Expected is the target's content when it was read: if something else saved it since, nothing is replaced.
function Write-DevConfigPolicyBytes {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [byte[]] $Bytes,
        [AllowNull()] [byte[]] $Expected
    )
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $suffix = [guid]::NewGuid().ToString('N')
    $temporary = "$Path.$suffix.new"
    $backup = "$Path.$suffix.bak"
    try {
        [IO.File]::WriteAllBytes($temporary, $Bytes)
        $exists = Test-Path -LiteralPath $Path
        $current = if ($exists) { [IO.File]::ReadAllBytes($Path) } else { $null }
        $unchanged = if ($null -eq $Expected) { -not $exists } else {
            $exists -and [BitConverter]::ToString($current) -eq [BitConverter]::ToString($Expected)
        }
        if (-not $unchanged) {
            throw "$Path changed while setup was updating it, so it was left as it is. Run setup again."
        }
        if ($exists) {
            [IO.File]::Replace($temporary, $Path, $backup)
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
}

function Write-DevConfigPolicyFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries
    )
    $expected = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllBytes($Path) } else { $null }
    Write-DevConfigPolicyBytes -Path $Path -Bytes (ConvertTo-DevConfigPolicyBytes -Entries $Entries) -Expected $expected
}

function ConvertTo-DevConfigPolicyData {
    param(
        [Parameter(Mandatory)] [string] $Type,
        [Parameter(Mandatory)] $Value
    )
    switch ($Type) {
        'DWord'  { return [pscustomobject]@{ Type = 4; Data = [BitConverter]::GetBytes([uint32]$Value) } }
        'QWord'  { return [pscustomobject]@{ Type = 11; Data = [BitConverter]::GetBytes([uint64]$Value) } }
        'String' { return [pscustomobject]@{ Type = 1; Data = [Text.Encoding]::Unicode.GetBytes("$Value`0") } }
        default  { throw "A Group Policy setting can't have registry type $Type." }
    }
}

# Policy keys are stored without the hive; only machine policies (HKLM) are supported.
function Get-DevConfigPolicyKey {
    param(
        [Parameter(Mandatory)] [string] $KeyPath
    )
    if ($KeyPath -notmatch '^HKLM\\(.+)$') {
        throw "Only machine (HKLM) policies can be written to Group Policy: $KeyPath"
    }
    return $Matches[1]
}

# True when the policy is set to the value, or with -Absent when it isn't configured. A delete marker for the
# value (gpedit's "**del.<name>") means neither, since the next refresh would delete the value.
function Test-DevConfigMachinePolicy {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [string] $Type = 'DWord',
        $Value,
        [switch] $Absent,
        [string] $Path = $Script:DevConfigMachinePolicyPath
    )
    $key = Get-DevConfigPolicyKey -KeyPath $KeyPath
    $matching = @(Read-DevConfigPolicyFile -Path $Path | Where-Object {
        $_.Key -eq $key -and ($_.ValueName -eq $ValueName -or $_.ValueName -eq "**del.$ValueName")
    })
    if ($Absent) {
        return $matching.Count -eq 0
    }
    if ($matching.Count -ne 1 -or $matching[0].ValueName -ne $ValueName) {
        return $false
    }
    $expected = ConvertTo-DevConfigPolicyData -Type $Type -Value $Value
    return $matching[0].Type -eq $expected.Type -and [BitConverter]::ToString($matching[0].Data) -eq [BitConverter]::ToString($expected.Data)
}

# Sets or removes one policy, keeping every other policy in the file, and bumps the machine version in gpt.ini
# so the next Group Policy refresh applies it. Both files are worked out before either is written.
function Set-DevConfigMachinePolicy {
    param(
        [Parameter(Mandatory)] [string] $KeyPath,
        [Parameter(Mandatory)] [string] $ValueName,
        [string] $Type = 'DWord',
        $Value,
        [switch] $Remove,
        [string] $Path = $Script:DevConfigMachinePolicyPath,
        [string] $IniPath = $Script:DevConfigGroupPolicyIniPath
    )
    $key = Get-DevConfigPolicyKey -KeyPath $KeyPath
    $original = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllBytes($Path) } else { $null }
    $existing = if ($null -ne $original) { @(ConvertFrom-DevConfigPolicyBytes -Bytes $original -Path $Path) } else { @() }
    $entries = @($existing | Where-Object {
        -not ($_.Key -eq $key -and ($_.ValueName -eq $ValueName -or $_.ValueName -eq "**del.$ValueName"))
    })
    if (-not $Remove) {
        $data = ConvertTo-DevConfigPolicyData -Type $Type -Value $Value
        $entries += [pscustomobject]@{ Key = $key; ValueName = $ValueName; Type = $data.Type; Data = $data.Data }
    }
    $iniOriginal = if (Test-Path -LiteralPath $IniPath) { [IO.File]::ReadAllBytes($IniPath) } else { $null }
    $iniText = if ($null -ne $iniOriginal) { [Text.Encoding]::ASCII.GetString($iniOriginal) } else { '' }
    $iniBytes = [Text.Encoding]::ASCII.GetBytes((Update-DevConfigGroupPolicyIniText -Text $iniText))

    Write-DevConfigPolicyBytes -Path $Path -Bytes (ConvertTo-DevConfigPolicyBytes -Entries $entries) -Expected $original
    Write-DevConfigPolicyBytes -Path $IniPath -Bytes $iniBytes -Expected $iniOriginal
}

# Bumps the machine version and lists the Registry extension, changing only [General].
function Update-DevConfigGroupPolicyIniText {
    param(
        [AllowEmptyString()] [string] $Text
    )
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($line in ($Text -split "\r?\n")) { $lines.Add($line) }
    while ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }

    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[General\]\s*$') { $start = $i; break }
    }
    if ($start -lt 0) {
        $lines.Insert(0, '[General]')
        $start = 0
    }
    $end = $lines.Count
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[') { $end = $i; break }
    }
    $find = {
        param([string] $Name)
        for ($i = $start + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match "^\s*$Name\s*=") { return $i }
        }
        return -1
    }

    $versionIndex = & $find 'Version'
    $version = [uint32]0
    if ($versionIndex -ge 0 -and $lines[$versionIndex] -match '=\s*(\d+)\s*$') {
        $version = [uint32]$Matches[1]
    }
    # The low word counts machine changes; the high word is the user version and stays as it is.
    $machine = (($version -band 0xFFFF) + 1) -band 0xFFFF
    if ($machine -eq 0) { $machine = 1 }
    $newVersion = "Version=$(($version -band 0xFFFF0000) -bor $machine)"
    if ($versionIndex -ge 0) {
        $lines[$versionIndex] = $newVersion
    } else {
        $lines.Insert($start + 1, $newVersion)
        $end++
    }

    $namesIndex = & $find 'gPCMachineExtensionNames'
    $groups = @()
    if ($namesIndex -ge 0) {
        $groups = @([regex]::Matches(($lines[$namesIndex] -replace '^[^=]*=', ''), '\[[^\]]*\]') | ForEach-Object { $_.Value })
    }
    $registryGroup = @($groups | Where-Object { $_ -like '`[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}*' })
    if ($registryGroup.Count -eq 0) {
        $groups += $Script:DevConfigRegistryPolicyExtension
    } elseif ($registryGroup[0] -notlike '*{0F6B957D-509E-11D1-A7CC-0000F87571E3}*') {
        $guids = @([regex]::Matches($registryGroup[0], '\{[^}]+\}') | ForEach-Object { $_.Value })
        $tools = @(@($guids | Select-Object -Skip 1) + '{0F6B957D-509E-11D1-A7CC-0000F87571E3}' | Sort-Object -Unique)
        $groups = @($groups | ForEach-Object { if ($_ -eq $registryGroup[0]) { "[$($guids[0])$($tools -join '')]" } else { $_ } })
    }
    $names = 'gPCMachineExtensionNames=' + (($groups | Sort-Object) -join '')
    if ($namesIndex -ge 0) { $lines[$namesIndex] = $names } else { $lines.Insert($start + 1, $names) }

    return (($lines.ToArray() -join "`r`n") + "`r`n")
}
# Asks Windows to apply the machine policy now; the value is also written directly, so a slow refresh doesn't matter.
function Invoke-DevConfigGroupPolicyRefresh {
    $gpupdate = Join-Path $env:SystemRoot 'System32\gpupdate.exe'
    $result = Invoke-DevConfigNativeCommand -FilePath $gpupdate -Arguments @('/target:computer', '/wait:120') -TimeoutSeconds 180
    if ($result.ExitCode -ne 0) {
        throw "Group Policy didn't refresh (gpupdate.exe returned $($result.ExitCode))."
    }
}

function New-DevConfigMachinePolicyStep {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Operation,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Description,
        [switch] $BestEffort,
        [string[]] $SkipIds
    )
    $remove = $Operation.kind -eq 'registry.remove'
    New-DevConfigStep -Name $Name -Description $Description -BestEffort:$BestEffort -SkipIds $SkipIds `
        -Check {
            param($KeyPath, $ValueName, $Value, $Type, $Remove)
            if ($Remove) {
                return (Test-DevConfigMachinePolicy -KeyPath $KeyPath -ValueName $ValueName -Absent) -and
                    (Test-DevConfigRegistryValueAbsent -KeyPath $KeyPath -ValueName $ValueName)
            }
            return (Test-DevConfigMachinePolicy -KeyPath $KeyPath -ValueName $ValueName -Type $Type -Value $Value) -and
                (Test-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value)
        } `
        -Apply {
            param($KeyPath, $ValueName, $Value, $Type, $Remove)
            Set-DevConfigMachinePolicy -KeyPath $KeyPath -ValueName $ValueName -Type $Type -Value $Value -Remove:$Remove
            $refreshFailure = $null
            try {
                Invoke-DevConfigGroupPolicyRefresh
            } catch {
                $refreshFailure = $_.Exception.Message
            }
            # Group Policy owns the value now; writing it too makes it take effect even before a refresh.
            if ($Remove) {
                if (-not (Test-DevConfigRegistryValueAbsent -KeyPath $KeyPath -ValueName $ValueName)) {
                    Remove-ItemProperty -LiteralPath (Convert-DevConfigRegistryPath -KeyPath $KeyPath) -Name $ValueName -ErrorAction Stop
                }
            } elseif (-not (Test-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value)) {
                Set-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value -Type $Type
            }
            if ($refreshFailure) {
                Set-DevConfigStepUnverified -Reason "The policy is saved, but $refreshFailure It applies at the next restart."
            }
        } `
        -ArgumentList @($Operation.keyPath, $Operation.valueName, $Operation.value, $(if ($Operation.type) { $Operation.type } else { 'DWord' }), $remove)
}

function Get-DevConfigRegistryOperation {
    param(
        [Parameter(Mandatory)] [hashtable] $Setting,
        [switch] $Reset
    )
    foreach ($key in @('Name', 'KeyPath', 'ValueName')) {
        if (-not $Setting.ContainsKey($key) -or -not $Setting[$key]) {
            throw 'A registry declaration requires Name, KeyPath, and ValueName.'
        }
    }
    $remove = $Reset -and -not $Setting.ContainsKey('ResetValue')
    $value = $Setting['Value']
    if ($Reset) { $value = $Setting['ResetValue'] }
    if ($remove) { $value = $null }
    return [ordered]@{
        kind      = if ($remove) { 'registry.remove' } else { 'registry.set' }
        keyPath   = $Setting.KeyPath
        valueName = $Setting.ValueName
        type      = if ($remove) { $null } elseif ($Setting.ContainsKey('Type')) { $Setting.Type } else { 'DWord' }
        value     = $value
    }
}

# HKLM settings and policies need administrator rights, so they run in the machine phase; other HKCU settings belong
# to the signed-in user and run in the user phase. A setting can name its phase with Scope, as HKCU policies do,
# since a standard user can't write them.
function Get-DevConfigRegistryStepScope {
    param(
        [Parameter(Mandatory)] [hashtable] $Setting
    )
    if ($Setting['Scope']) {
        return [string]$Setting['Scope']
    }
    if ($Setting['Policy'] -eq 'Machine' -or $Setting.KeyPath -match '^HKLM\\') {
        return 'Machine'
    }
    if ($Setting.KeyPath -match '^HKCU\\') {
        return 'User'
    }
    throw "Registry setting '$($Setting.Name)' needs Scope Machine or User for $($Setting.KeyPath)."
}

function New-DevConfigRegistryStep {
    param(
        [Parameter(Mandatory)] [hashtable] $Setting,
        [switch] $Reset,
        # -Skip ids that leave the setting alone; the default is <phase>/<setting Name>, for applying and resetting alike.
        [string[]] $SkipIds
    )
    if (-not $SkipIds) {
        $SkipIds = @(Get-DevConfigSkipId -Name $Setting.Name)
    }
    $stepScope = Get-DevConfigRegistryStepScope -Setting $Setting
    $operation = Get-DevConfigRegistryOperation -Setting $Setting -Reset:$Reset
    if ($Setting['Policy'] -eq 'Machine') {
        $name = if ($Reset) { "$($Setting.Name)Reset" } else { $Setting.Name }
        $description = if ($Reset) { "Reset $($Setting.ValueName)" } else { $Setting.Description }
        return New-DevConfigMachinePolicyStep -Operation $operation -Name $name -Description $description `
            -BestEffort:($Reset -or [bool]$Setting['BestEffort']) -SkipIds $SkipIds
    }
    if ($operation.kind -eq 'registry.remove') {
        return New-DevConfigStep -Name "$($Setting.Name)Reset" -Description "Reset $($Setting.ValueName)" -BestEffort -SkipIds $SkipIds -Scope $stepScope `
            -Check {
                param($KeyPath, $ValueName)
                Test-DevConfigRegistryValueAbsent -KeyPath $KeyPath -ValueName $ValueName
            } `
            -Apply {
                param($KeyPath, $ValueName)
                $path = Convert-DevConfigRegistryPath -KeyPath $KeyPath
                Remove-ItemProperty -LiteralPath $path -Name $ValueName -ErrorAction Stop
            } `
            -ArgumentList @($operation.keyPath, $operation.valueName)
    }

    if ($Reset) {
        $Setting = $Setting.Clone()
        $Setting.Name = "$($Setting.Name)Reset"
        $Setting.Description = "Reset $($Setting.ValueName)"
        $Setting.BestEffort = $true
    }

    New-DevConfigStep -Name $Setting.Name -Description $Setting.Description -SkipIds $SkipIds -Scope $stepScope `
        -BestEffort:([bool]$Setting['BestEffort']) `
        -Check {
            param($KeyPath, $ValueName, $Value)
            Test-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value
        } `
        -Apply {
            param($KeyPath, $ValueName, $Value, $Type)
            Set-DevConfigRegistryValue -KeyPath $KeyPath -ValueName $ValueName -Value $Value -Type $Type
        } `
        -ArgumentList @($operation.keyPath, $operation.valueName, $operation.value, $operation.type)
}
