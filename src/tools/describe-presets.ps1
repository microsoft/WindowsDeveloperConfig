# Pure projection of the existing catalog reader, not a second inventory.
$Script:DevConfigDescriptionCapabilities = [ordered]@{
    'registry.set'             = 'registry.value/1'
    'package.winget'           = 'package.winget/2'
    'script.step'              = 'script.step/1'
    'visualstudio.components'  = 'visualstudio.components/1'
    'vscode.extensions'        = 'vscode.extensions/1'
    'script.scenario'          = 'script.scenario/1'
}
# Detection hints are data, never commands: a bare executable name, or a path rooted at one %VAR%.
$Script:DevConfigDetectCommandPattern = '^[A-Za-z0-9][A-Za-z0-9._+-]*\.(exe|cmd|bat)$'
$Script:DevConfigDetectPathPattern = '^%[A-Za-z_][A-Za-z0-9_()]*%(?!.*\\\.\.?(\\|$))(\\[^\\/:*?"<>|%]+)+$'
# Workload phase parameters that become a typed effect on the phase's step.
$Script:DevConfigParameterEffects = @{
    Components = @{ Kind = 'visualstudio.components'; Field = 'components'; Title = 'Add Visual Studio components' }
    Extensions = @{ Kind = 'vscode.extensions'; Field = 'extensions'; Title = 'Install VS Code extensions' }
}

function New-DevConfigDescribedItem {
    param(
        [Parameter(Mandatory)] $Record,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $GroupId,
        $Effect,
        [string] $Title
    )
    $isPackage = $Record.Contains('ids')
    $isRegistry = $Record.Contains('keyPath')
    $isPolicy = $isRegistry -and $Record.Contains('policy') -and $Record.policy -eq 'machine'
    if ($isRegistry) {
        $setting = @{
            Name = $Record.name; KeyPath = $Record.keyPath; ValueName = $Record.valueName
            Type = $Record.type; Value = $Record.value
        }
        if ($Record.hasReset) { $setting.ResetValue = $Record.resetValue }
    }
    if (-not $Effect) {
        $Effect = if ($isRegistry) {
            Get-DevConfigRegistryOperation -Setting $setting
        } elseif ($isPackage) {
            [ordered]@{
                kind = 'package.winget'
                intent = 'install-or-upgrade'
                alternatives = @(for ($i = 0; $i -lt @($Record.ids).Count; $i++) {
                    $alternative = [ordered]@{ id = $Record.ids[$i].id; conditionText = $Record.ids[$i].when }
                    if ($Record.detect -and $Record.detect[$i]) { $alternative.detect = $Record.detect[$i] }
                    $alternative
                })
            }
        } else {
            [ordered]@{ kind = 'script.step'; name = $Record.name }
        }
    }
    $capability = $Script:DevConfigDescriptionCapabilities[$Effect.kind]
    if (-not $capability) { throw "Unsupported setup effect for $Id." }
    $reset = if ($isRegistry -and $Record.Contains('uninstall') -and $Record.uninstall -and $Record.kind -ne 'script') {
        [ordered]@{
            status = 'declared'
            effect = Get-DevConfigRegistryOperation -Setting $setting -Reset
            note = if ($isPolicy) {
                'Uninstall removes the value from the machine''s local Group Policy (Not Configured) as well as the registry; removing only the registry value is undone at the next Group Policy refresh. Not restoration of the previous machine state.'
            } else { 'Uninstall target, not restoration of the previous machine state; other cleanup may also run.' }
        }
    } else {
        [ordered]@{
            status = 'unknown'; effect = $null
            note = 'No standalone reset contract. Consult the script; preset changes are not rollback.'
        }
    }
    if (-not $Title) {
        $Title = if ($isPackage) {
            if ($Record.displayName) { $Record.displayName } else { $Record.name }
        } elseif ($Record.description) { $Record.description } else { $Record.name }
    }
    [ordered]@{
        id = $Id
        title = $Title
        description = if ($isPackage) { "Install or upgrade $Title; package-specific setup may also run." } else { $Record.description }
        groupId = $GroupId
        order = 0
        handler = $capability
        requiredCapabilities = @($capability)
        effect = $Effect
        detection = if ($isPolicy) {
            [ordered]@{ status = 'described'; semantics = 'Setup checks the registry value and the matching entry in the machine''s local Group Policy (Registry.pol); the registry value alone can read as set while the policy is not. Does not prove effective Windows behavior or applicability.' }
        } elseif ($isRegistry) {
            [ordered]@{ status = 'described'; semantics = 'Registry value equality only; does not prove effective Windows behavior or applicability.' }
        } elseif ($Effect.kind -eq 'package.winget' -and @($Effect.alternatives | Where-Object { $_.Contains('detect') }).Count) {
            [ordered]@{ status = 'hints'; semantics = 'Setup checks WinGet by package id. effect.alternatives[].detect hints are display-only, never executed, and may disagree with WinGet.' }
        } elseif ($Effect.kind -eq 'package.winget') {
            [ordered]@{ status = 'unknown'; semantics = 'Setup checks WinGet by package id; no verified display hints are declared.' }
        } else {
            [ordered]@{ status = 'unknown'; semantics = 'Script-owned check; not exported for native evaluation.' }
        }
        reset = $reset
        applicability = [ordered]@{ status = 'unknown'; note = 'Runtime checks and policies remain script-owned.' }
        dependencies = [ordered]@{ status = 'unknown'; itemIds = @() }
        implications = [ordered]@{
            elevation = if ($isRegistry -and $Record.keyPath -like 'HKLM\*') { 'required' } else { 'unknown' }
            restart = 'unknown'
            security = 'not-assessed'
        }
        sourceUrl = $Record.url
    }
}

function ConvertTo-DevConfigPresetDescription {
    param(
        [Parameter(Mandatory)] $Catalog,
        [Parameter(Mandatory)] [string] $RepoRoot
    )
    $helperPath = 'src\windows-dev-config\steps\_registry.ps1'
    $localHelper = Join-Path $PSScriptRoot '..\windows-dev-config\steps\_registry.ps1'
    $inputHelper = Join-Path $RepoRoot $helperPath
    # Never execute code from an alternate input tree, or describe it using a different handler.
    if ([IO.File]::ReadAllText($localHelper).Replace("`r`n", "`n") -cne
        [IO.File]::ReadAllText($inputHelper).Replace("`r`n", "`n")) {
        throw 'The input registry handler differs from this generator. Use the generator from the same revision.'
    }
    . $localHelper

    $groups = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Catalog.phases.Count; $i++) {
        $phase = $Catalog.phases[$i]
        $groups.Add([ordered]@{
            id = [IO.Path]::GetFileNameWithoutExtension($phase.file)
            title = $phase.title
            titleWhenStandard = $phase.titleWhenPartial
            order = $i
        })
    }
    $items = [System.Collections.Generic.List[object]]::new()
    $byId = @{}
    # One item per identity. A second declaration of the same identity must describe the same effect.
    $addItem = {
        param($item, [bool] $Standard, [bool] $Full)
        $existing = $byId[$item.id]
        if ($existing) {
            if (($existing.effect | ConvertTo-Json -Depth 16 -Compress) -cne ($item.effect | ConvertTo-Json -Depth 16 -Compress) -or
                $existing.groupId -ne $item.groupId) {
                throw "$($item.id) is declared with different effects; give the variant its own identity."
            }
            return $existing
        }
        $item.order = $items.Count
        $item.membership = [ordered]@{ standard = $Standard; full = $Full }
        $items.Add($item); $byId[$item.id] = $item
        return $item
    }

    foreach ($record in @($Catalog.packages) + @($Catalog.tweaks) + @($Catalog.steps)) {
        if (-not $record.partial -and -not $record.full) { continue }
        $isPackage = $record.Contains('ids')
        $id = if ($isPackage) { "packages/$($record.name)" } else { $record.id }
        $group = if ($isPackage) { 'packages' } else { [IO.Path]::GetFileNameWithoutExtension($record.phase) }
        $null = & $addItem (New-DevConfigDescribedItem -Record $record -Id $id -GroupId $group) ([bool]$record.partial) ([bool]$record.full)
    }
    foreach ($item in $items) {
        if ($item.groupId -notin $groups.id) { throw "Unknown group for $($item.id)." }
    }
    $presets = @(
        foreach ($preset in @(@{ Id = 'standard'; Title = 'Standard'; Action = 'Partial' }, @{ Id = 'full'; Title = 'Full'; Action = 'Full' })) {
            $presetItems = @($items | Where-Object { $_.membership[$preset.Id] })
            [ordered]@{
                id = $preset.Id
                title = $preset.Title
                scriptAction = $preset.Action
                groupIds = @($Catalog.actions[$preset.Action] | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
                itemIds = @($presetItems | ForEach-Object { $_.id })
                requiredCapabilities = @($presetItems | ForEach-Object { $_.requiredCapabilities } | Select-Object -Unique)
            }
        }
    )

    $addGroup = {
        param([string] $Id, [string] $Title)
        if ($Id -notin $groups.id) { $groups.Add([ordered]@{ id = $Id; title = $Title; titleWhenStandard = $null; order = $groups.Count }) }
    }
    $workloads = @(
        for ($order = 0; $order -lt $Catalog.workloads.Count; $order++) {
            $w = $Catalog.workloads[$order]
            $source = @($Catalog.workloadSources | Where-Object { $_.id -ceq $w.id })
            if ($source.Count -ne 1) { throw "No declarations were read for workload $($w.id)." }
            $source = $source[0]
            $phases = [System.Collections.Generic.List[object]]::new()
            $itemIds = [System.Collections.Generic.List[string]]::new()
            $take = { param($item) if ($item.id -notin $itemIds) { $itemIds.Add($item.id) } }
            if ($w.kind -eq 'engine') {
                foreach ($ph in $source.phases) {
                    $groupId = [IO.Path]::GetFileNameWithoutExtension($ph.file)
                    & $addGroup $groupId $ph.title
                    $phases.Add([ordered]@{ groupId = $groupId; title = $ph.title })
                    foreach ($record in $ph.packages) {
                        & $take (& $addItem (New-DevConfigDescribedItem -Record $record -Id "packages/$($record.name)" -GroupId 'packages') $false $false)
                    }
                    foreach ($record in $ph.tweaks) {
                        & $take (& $addItem (New-DevConfigDescribedItem -Record $record -Id $record.id -GroupId $groupId) $false $false)
                    }
                    $parameterNames = @(if ($ph.parameters -and $ph.file -ne 'packages.ps1') { $ph.parameters.Keys })
                    foreach ($name in $parameterNames) {
                        if (-not $Script:DevConfigParameterEffects.ContainsKey($name)) { throw "Workload $($w.id) passes $($ph.file) a -$name parameter no effect describes." }
                    }
                    if ($parameterNames.Count -gt 0 -and @($ph.steps).Count -ne 1) { throw "Workload $($w.id) parameterizes $($ph.file), which declares $(@($ph.steps).Count) steps." }
                    foreach ($record in $ph.steps) {
                        if ($parameterNames.Count -eq 0) {
                            & $take (& $addItem (New-DevConfigDescribedItem -Record $record -Id $record.id -GroupId $groupId) $false $false)
                            continue
                        }
                        # The same step with this workload's values: a workload-scoped identity with a typed effect.
                        $kind = $Script:DevConfigParameterEffects[$parameterNames[0]]
                        if ($parameterNames.Count -ne 1) { throw "Workload $($w.id) passes $($ph.file) more than one described parameter." }
                        $effect = [ordered]@{ kind = $kind.Kind; step = $record.name }
                        $effect[$kind.Field] = @(foreach ($value in @($ph.parameters[$parameterNames[0]])) {
                                $alternatives = if ($value -is [string]) { @([ordered]@{ id = $value; conditionText = '' }) }
                                elseif ($value -is [System.Collections.IDictionary] -and $value.Contains('oneOf')) {
                                    @($value.oneOf | ForEach-Object { [ordered]@{ id = $_.value; conditionText = $_.when } })
                                } else { throw "Workload $($w.id) passes $($ph.file) a -$($parameterNames[0]) value that isn't text." }
                                [ordered]@{ alternatives = [object[]] @($alternatives) }
                            })
                        $item = New-DevConfigDescribedItem -Record $record -Id "workloads/$($w.id)/$($record.id)" -GroupId $groupId -Effect $effect -Title $(if ($record.description) { $record.description } else { $kind.Title })
                        if (-not $item.description) {
                            $item.description = "$($kind.Title): $(($effect[$kind.Field] | ForEach-Object { ($_.alternatives | ForEach-Object { $_.id }) -join ' or ' }) -join ', ')"
                        }
                        & $take (& $addItem $item $false $false)
                    }
                }
            } elseif ($w.kind -eq 'ai-scenario') {
                & $addGroup 'ai-scenarios' 'AI scenario'
                $phases.Add([ordered]@{ groupId = 'ai-scenarios'; title = $w.title })
                $record = [ordered]@{ name = $w.id; description = $w.description; url = $w.url }
                $effect = [ordered]@{ kind = 'script.scenario'; scenario = $w.id; entryPoint = "src/Workloads/$($w.id)/install.ps1" }
                $item = New-DevConfigDescribedItem -Record $record -Id "workloads/$($w.id)/scenario" -GroupId 'ai-scenarios' -Effect $effect -Title $w.title
                $item.detection.semantics = 'Scenario-owned checks and hardware detection; not exported for native evaluation.'
                & $take (& $addItem $item $false $false)
            } else {
                throw "Workload $($w.id) has kind $($w.kind), which descriptions don't cover yet."
            }
            $rule = $w.Contains('minimumOSVersionRule') ? $w.minimumOSVersionRule : $null
            $minimumOS = if ($null -eq $rule) { $null } elseif ($rule -is [string]) {
                [ordered]@{ alternatives = @([ordered]@{ version = $rule; conditionText = '' }) }
            } else {
                [ordered]@{ alternatives = @($rule.oneOf | ForEach-Object { [ordered]@{ version = $_.value; conditionText = $_.when } }) }
            }
            [ordered]@{
                id = $w.id
                title = $w.title
                description = $w.description
                kind = $w.kind
                category = $w.group
                order = $order
                minimumOSVersion = $minimumOS
                setupNote = $w.Contains('setupNote') ? $w.setupNote : $null
                uninstallWarning = $w.Contains('uninstallWarning') ? $w.uninstallWarning : $null
                notes = @($w.Contains('notes') ? $w.notes : @())
                phases = @($phases)
                itemIds = @($itemIds)
                requiredCapabilities = @($itemIds | ForEach-Object { $byId[$_].requiredCapabilities } | Select-Object -Unique)
                scriptArguments = $w.arguments
                oneLiner = $w.oneLiner
                sourceUrl = $w.url
                runtimes = @($w.Contains('runtimes') ? @($w.runtimes | ForEach-Object {
                        [ordered]@{ id = $_.id; title = $_.title; description = $_.installs; oneLiner = $_.oneLiner; scriptArguments = $_.arguments }
                    }) : @())
                variants = @($source.variants)
            }
        }
    )
    foreach ($item in $items) { $item.Remove('membership') }
    [ordered]@{
        '$comment' = 'Generated from unsigned src declarations. Description only, not a signed release or an execution plan.'
        schemaVersion = 4
        capabilityVersion = 3
        requiredCapabilities = @($Script:DevConfigDescriptionCapabilities.Values)
        source = [ordered]@{
            repo = $Catalog.source.repo
            tree = 'unsigned-source'
            root = 'src/windows-dev-config'
            generator = 'src/tools/generate-catalog.ps1'
            commitPlaceholder = '{commit}'
        }
        execution = [ordered]@{
            supported = $false
            reason = 'Prototype descriptions only. No selection, planning, native apply, or resume contract is exported; signed release behavior remains in catalog/ v1.'
        }
        notes = @($Catalog.devconfig.setupNote) + @($Catalog.devconfig.notes) +
            @('Item order is display order, not an execution or dependency plan.',
              'Effects are not guaranteed exhaustive; registry entries can overlap script steps.',
              'Full to Standard is not rollback. Unknown does not mean safe, inapplicable, or unsupported.',
              'Workloads run their phases with the Full action. Items are shared by identity across presets and workloads.',
              'An AI scenario is one script.scenario item; what it installs depends on the hardware variant. Variants come from the AI capability matrix; matrix rows for ids that are not workloads are omitted.')
        presets = $presets
        workloads = $workloads
        groups = @($groups)
        items = @($items)
    }
}

function Assert-DevConfigPresetReferences {
    param([Parameter(Mandatory)] $Description)
    foreach ($collection in @('items', 'groups', 'presets', 'workloads')) {
        $ids = @($Description[$collection] | ForEach-Object { $_.id })
        if (@($ids | Select-Object -Unique).Count -ne $ids.Count) { throw "Duplicate $collection identity." }
    }
    $itemsById = @{}
    foreach ($item in $Description.items) { $itemsById[$item.id] = $item }
    foreach ($item in $Description.items) {
        if ($item.groupId -notin $Description.groups.id) { throw "Unknown group for $($item.id)." }
        $expected = $Script:DevConfigDescriptionCapabilities[$item.effect.kind]
        if (-not $expected) { throw "Unsupported setup effect for $($item.id)." }
        if ($item.handler -ne $expected -or $expected -notin $item.requiredCapabilities) {
            throw "Inconsistent handler/capability for $($item.id)."
        }
        foreach ($alternative in @($item.effect.Contains('alternatives') ? $item.effect.alternatives : @())) {
            if (-not $alternative.Contains('detect')) { continue }
            $hint = $alternative.detect
            if ($hint.Contains('arpDisplayName') -and $hint.Contains('arpDisplayNamePrefix')) { throw "Conflicting ARP hints for $($item.id)." }
            foreach ($command in @($hint['commands'])) { if ($command -and $command -notmatch $Script:DevConfigDetectCommandPattern) { throw "Invalid command hint '$command' for $($item.id)." } }
            foreach ($path in @($hint['paths'])) { if ($path -and $path -notmatch $Script:DevConfigDetectPathPattern) { throw "Invalid path hint '$path' for $($item.id)." } }
        }        foreach ($capability in $item.requiredCapabilities) {
            if ($capability -notin $Description.requiredCapabilities) { throw "Undeclared capability for $($item.id)." }
        }
    }
    $assertCapabilities = {
        param($entry, [string] $Label)
        $needed = @($entry.itemIds | ForEach-Object { $itemsById[$_].requiredCapabilities } | Select-Object -Unique)
        if ((@($needed | Sort-Object) -join ',') -cne (@($entry.requiredCapabilities | Sort-Object) -join ',')) { throw "$Label requiredCapabilities don't match its items." }
    }
    foreach ($preset in $Description.presets) {
        $action = if ($preset.id -eq 'standard') { 'Partial' } else { 'Full' }
        if ($preset.scriptAction -ne $action) { throw "Incorrect script action for $($preset.id)." }
        foreach ($groupId in $preset.groupIds) {
            if ($groupId -notin $Description.groups.id) { throw "Unknown preset group $groupId." }
        }
        foreach ($itemId in $preset.itemIds) {
            $item = $itemsById[$itemId]
            if (-not $item -or $item.groupId -notin $preset.groupIds) { throw "Invalid preset item reference $itemId." }
        }
        & $assertCapabilities $preset "Preset $($preset.id)"
    }
    foreach ($workload in $Description.workloads) {
        $groupIds = @($workload.phases | ForEach-Object { $_.groupId })
        if (@($groupIds | Select-Object -Unique).Count -ne $groupIds.Count) { throw "Duplicate phase group in workload $($workload.id)." }
        foreach ($groupId in $groupIds) {
            if ($groupId -notin $Description.groups.id) { throw "Unknown group $groupId in workload $($workload.id)." }
        }
        if (@($workload.itemIds).Count -eq 0) { throw "Workload $($workload.id) describes no items." }
        foreach ($itemId in $workload.itemIds) {
            $item = $itemsById[$itemId]
            # Packages are installed by the packages phase.
            if (-not $item -or $item.groupId -notin $groupIds) { throw "Invalid workload item reference $itemId in $($workload.id)." }
            if ($itemId -like 'workloads/*' -and $itemId -notlike "workloads/$($workload.id)/*") { throw "Workload $($workload.id) references another workload's item $itemId." }
        }
        & $assertCapabilities $workload "Workload $($workload.id)"
    }
}