# Checks machine policies written through local Group Policy (Registry.pol and gpt.ini) without touching the
# machine: every file lives in a temp folder, and a copy of this PC's own Registry.pol is used when there is one.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
. (Join-Path $sourceRoot 'steps\_registry.ps1')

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

$work = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-gpo-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
try {
    $pol = Join-Path $work 'Machine\Registry.pol'
    $ini = Join-Path $work 'gpt.ini'
    $key = 'HKLM\SOFTWARE\Policies\Microsoft\Dsh'

    # A missing store is created with the policy and the Registry extension.
    Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $pol -IniPath $ini
    $bytes = [IO.File]::ReadAllBytes($pol)
    Assert-Check ([Text.Encoding]::ASCII.GetString($bytes, 0, 4) -eq 'PReg' -and [BitConverter]::ToUInt32($bytes, 4) -eq 1) 'A new Registry.pol has the PReg v1 header'
    Assert-Check (Test-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $pol) 'The policy reads back as DWORD 0'
    Assert-Check (-not (Test-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 1 -Path $pol)) 'A different value does not match'
    $iniText = [IO.File]::ReadAllText($ini)
    Assert-Check ($iniText -match '(?m)^\[General\]' -and $iniText -match '(?m)^Version=1\r?$') 'A new gpt.ini starts the machine version at 1'
    Assert-Check ($iniText -match '\[\{35378EAC-683F-11D2-A89A-00C04FBBCFA2\}\{0F6B957D-509E-11D1-A7CC-0000F87571E3\}\]') 'gpt.ini lists the Registry extension'

    # Other policies, the user version, and other extensions are kept.
    $other = ConvertTo-DevConfigPolicyData -Type String -Value 'about:blank'
    Write-DevConfigPolicyFile -Path $pol -Entries @(
        [pscustomobject]@{ Key = 'SOFTWARE\Policies\Microsoft\Edge'; ValueName = 'NewTabPageLocation'; Type = $other.Type; Data = $other.Data }
        [pscustomobject]@{ Key = 'SOFTWARE\Policies\Microsoft\Dsh'; ValueName = '**del.AllowNewsAndInterests'; Type = 1; Data = [Text.Encoding]::Unicode.GetBytes(" `0") }
    )
    [IO.File]::WriteAllLines($ini, @('[General]', 'gPCMachineExtensionNames=[{827D319E-6EAC-11D2-A4EA-00C04F79F83A}{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}]', 'Version=131077', 'gPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]'))
    Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $pol -IniPath $ini
    $entries = @(Read-DevConfigPolicyFile -Path $pol)
    Assert-Check ($entries.Count -eq 2 -and @($entries | Where-Object ValueName -eq 'NewTabPageLocation').Count -eq 1) 'Other policies are kept'
    Assert-Check (@($entries | Where-Object ValueName -like '`*`*del.*').Count -eq 0) 'A delete marker for the same value is replaced'
    $iniText = [IO.File]::ReadAllText($ini)
    Assert-Check ($iniText -match '(?m)^Version=131078\r?$') 'The machine version goes up by one and the user version is kept'
    Assert-Check ($iniText -match 'gPCMachineExtensionNames=\[\{35378EAC-683F-11D2-A89A-00C04FBBCFA2\}\{0F6B957D-509E-11D1-A7CC-0000F87571E3\}\]\[\{827D319E') 'The Registry extension is added in GUID order, keeping the others'
    Assert-Check ($iniText -match 'gPCUserExtensionNames=\[\{35378EAC-683F-11D2-A89A-00C04FBBCFA2\}\{D02B1F73') 'User extensions are left alone'

    # Setting it again doesn't duplicate it; removing takes only that policy out.
    Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $pol -IniPath $ini
    Assert-Check (@(Read-DevConfigPolicyFile -Path $pol).Count -eq 2) 'Setting the same policy again replaces it'
    Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Remove -Path $pol -IniPath $ini
    $entries = @(Read-DevConfigPolicyFile -Path $pol)
    Assert-Check ($entries.Count -eq 1 -and $entries[0].ValueName -eq 'NewTabPageLocation') 'Reset removes only that policy'
    Assert-Check (Test-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Absent -Path $pol) 'The removed policy reads back as absent'

    # An LGPO-style Registry extension group gains the tool GUID; other sections are left alone.
    [IO.File]::WriteAllLines($ini, @('[Other]', 'Version=7', '[General]', 'gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]', 'Version=5'))
    Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $pol -IniPath $ini
    $iniLines = [IO.File]::ReadAllLines($ini)
    Assert-Check ($iniLines[1] -eq 'Version=7' -and $iniLines -contains 'Version=6') 'Only [General] gets the new version'
    Assert-Check ($iniLines -contains 'gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{0F6B957D-509E-11D1-A7CC-0000F87571E3}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]') 'An existing Registry extension group gains the Administrative Templates tool'

    # A delete marker means neither set nor not configured.
    $marker = [pscustomobject]@{ Key = 'SOFTWARE\Policies\Microsoft\Dsh'; ValueName = '**del.AllowNewsAndInterests'; Type = 1; Data = [Text.Encoding]::Unicode.GetBytes(" `0") }
    $markerPol = Join-Path $work 'marker.pol'
    Write-DevConfigPolicyFile -Path $markerPol -Entries @($marker)
    Assert-Check (-not (Test-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Absent -Path $markerPol)) 'A delete marker is not "not configured"'
    $set = ConvertTo-DevConfigPolicyData -Type DWord -Value 0
    Write-DevConfigPolicyFile -Path $markerPol -Entries @([pscustomobject]@{ Key = $marker.Key; ValueName = 'AllowNewsAndInterests'; Type = $set.Type; Data = $set.Data }, $marker)
    Assert-Check (-not (Test-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $markerPol)) 'A value with a delete marker beside it is not set'

    # Text that isn't valid UTF-16 is refused rather than rewritten with replacement characters.
    $surrogate = Join-Path $work 'surrogate.pol'
    $bad = [Collections.Generic.List[byte]]::new()
    $bad.AddRange([Text.Encoding]::ASCII.GetBytes('PReg')); $bad.AddRange([BitConverter]::GetBytes([uint32]1))
    $bad.AddRange([Text.Encoding]::Unicode.GetBytes('[')); $bad.AddRange([byte[]](0x00, 0xD8)); $bad.AddRange([Text.Encoding]::Unicode.GetBytes("`0;x`0;"))
    $bad.AddRange([BitConverter]::GetBytes([uint32]4)); $bad.AddRange([Text.Encoding]::Unicode.GetBytes(';')); $bad.AddRange([BitConverter]::GetBytes([uint32]4))
    $bad.AddRange([Text.Encoding]::Unicode.GetBytes(';')); $bad.AddRange([BitConverter]::GetBytes([uint32]1)); $bad.AddRange([Text.Encoding]::Unicode.GetBytes(']'))
    [IO.File]::WriteAllBytes($surrogate, $bad.ToArray())
    $threw = $false
    try { Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $surrogate -IniPath $ini } catch { $threw = $_.Exception.Message -like '*left as it is*' }
    Assert-Check ($threw -and [BitConverter]::ToString([IO.File]::ReadAllBytes($surrogate)) -eq [BitConverter]::ToString($bad.ToArray())) 'An unpaired surrogate is refused and the file stays unchanged'

    # A save by something else between reading and writing is never overwritten.
    $raced = Join-Path $work 'raced.pol'
    Write-DevConfigPolicyFile -Path $raced -Entries @()
    $snapshot = [IO.File]::ReadAllBytes($raced)
    Write-DevConfigPolicyFile -Path $raced -Entries @($marker)
    $after = [IO.File]::ReadAllBytes($raced)
    $threw = $false
    try { Write-DevConfigPolicyBytes -Path $raced -Bytes $snapshot -Expected $snapshot } catch { $threw = $_.Exception.Message -like '*changed while setup*' }
    Assert-Check ($threw -and [BitConverter]::ToString([IO.File]::ReadAllBytes($raced)) -eq [BitConverter]::ToString($after)) 'A file saved by someone else meanwhile is left as they saved it'
    Assert-Check (@(Get-ChildItem -LiteralPath $work -Filter '*.new').Count -eq 0 -and @(Get-ChildItem -LiteralPath $work -Filter '*.bak').Count -eq 0) 'No staging or backup files are left behind'

    # A damaged file is never rewritten.
    $damaged = Join-Path $work 'damaged.pol'
    [IO.File]::WriteAllBytes($damaged, [byte[]](0x50, 0x52, 0x65, 0x67, 1, 0, 0, 0, 0x5B, 0))
    $before = [IO.File]::ReadAllBytes($damaged)
    $threw = $false
    try { Set-DevConfigMachinePolicy -KeyPath $key -ValueName 'AllowNewsAndInterests' -Value 0 -Path $damaged -IniPath $ini } catch { $threw = $_.Exception.Message -like '*left as it is*' }
    Assert-Check ($threw -and [BitConverter]::ToString([IO.File]::ReadAllBytes($damaged)) -eq [BitConverter]::ToString($before)) 'A damaged Registry.pol fails and stays unchanged'

    $threw = $false
    try { Set-DevConfigMachinePolicy -KeyPath 'HKCU\SOFTWARE\Policies\Fixture' -ValueName 'X' -Value 1 -Path $pol -IniPath $ini } catch { $threw = $true }
    Assert-Check $threw 'Only HKLM policies are accepted'

    # This PC's own policy file round-trips byte for byte.
    $real = Join-Path $env:SystemRoot 'System32\GroupPolicy\Machine\Registry.pol'
    if ((Test-Path -LiteralPath $real) -and (Get-Item -LiteralPath $real).Length -gt 0) {
        $copy = Join-Path $work 'real.pol'
        Copy-Item -LiteralPath $real -Destination $copy
        $original = [IO.File]::ReadAllBytes($copy)
        Write-DevConfigPolicyFile -Path $copy -Entries @(Read-DevConfigPolicyFile -Path $copy)
        Assert-Check ([BitConverter]::ToString([IO.File]::ReadAllBytes($copy)) -eq [BitConverter]::ToString($original)) "This PC's Registry.pol reads and writes back unchanged"
    } else {
        Write-Host 'SKIP  No local Registry.pol to round-trip' -ForegroundColor DarkGray
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# The widgets setting is declared as a machine policy and still describes the same registry value.
function Get-DevConfigSkipId { param([string] $Name) "registry-taskbar-search/$Name" }
function New-DevConfigStep { param($Name, $Description, [switch] $BestEffort, $Check, $Apply, $ArgumentList, [string[]] $SkipIds) [pscustomobject]@{ Name = $Name; BestEffort = [bool]$BestEffort; ArgumentList = $ArgumentList; SkipIds = $SkipIds } }
# The definitions build the steps; the phase registers none of its own for registry settings.
function Invoke-DevConfigSteps { param($Steps, $Packages = @()) Resolve-DevConfigPlanSteps -Operations @($Steps) -Packages $Packages }
. (Join-Path $sourceRoot 'steps\_definitions.ps1')
. (Join-Path $sourceRoot 'steps\registry-taskbar-search.ps1')
# The phase builds its settings from definitions.json.
$Script:DevConfigPhaseName = 'registry-taskbar-search'
$Script:DevConfigPhaseSteps = $null
foreach ($action in 'Full', 'Uninstall') {
    $Script:DevConfigAction = $action
    $steps = @(Invoke-RegistryTaskbarSearchPhase)
    $widgets = @($steps | Where-Object { $_.Name -like 'WidgetServiceOff*' })
    Assert-Check ($widgets.Count -eq 1 -and $widgets[0].ArgumentList[0] -eq 'HKLM\SOFTWARE\Policies\Microsoft\Dsh' -and $widgets[0].ArgumentList[1] -eq 'AllowNewsAndInterests' -and $widgets[0].ArgumentList[4] -eq ($action -eq 'Uninstall') -and (@($widgets[0].SkipIds) -join ',') -eq 'registry-taskbar-search/WidgetServiceOff') "$action builds the Widgets step as a machine policy"
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
