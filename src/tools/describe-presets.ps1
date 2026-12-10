# Pure projection of the existing catalog reader, not a second inventory.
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

    $groups = @(
        for ($i = 0; $i -lt $Catalog.phases.Count; $i++) {
            $phase = $Catalog.phases[$i]
            [ordered]@{
                id = [IO.Path]::GetFileNameWithoutExtension($phase.file)
                title = $phase.title
                titleWhenStandard = $phase.titleWhenPartial
                order = $i
            }
        }
    )
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($record in @($Catalog.packages) + @($Catalog.tweaks) + @($Catalog.steps)) {
        if (-not $record.partial -and -not $record.full) { continue }
        $isPackage = $record.Contains('ids')
        $isRegistry = $record.Contains('keyPath')
        $id = if ($isPackage) { "packages/$($record.name)" } else { $record.id }
        $group = if ($isPackage) { 'packages' } else { [IO.Path]::GetFileNameWithoutExtension($record.phase) }
        $capability = if ($isRegistry) { 'registry.value/1' } elseif ($isPackage) { 'package.winget/1' } else { 'script.step/1' }
        $effect = if ($isRegistry) {
            $setting = @{
                Name = $record.name; KeyPath = $record.keyPath; ValueName = $record.valueName
                Type = $record.type; Value = $record.value
            }
            if ($record.hasReset) { $setting.ResetValue = $record.resetValue }
            Get-DevConfigRegistryOperation -Setting $setting
        } elseif ($isPackage) {
            [ordered]@{
                kind = 'package.winget'
                intent = 'install-or-upgrade'
                alternatives = @($record.ids | ForEach-Object {
                    [ordered]@{ id = $_.id; conditionText = $_.when }
                })
            }
        } else {
            [ordered]@{ kind = 'script.step'; name = $record.name }
        }
        $reset = if ($isRegistry -and $record.uninstall -and $record.kind -ne 'script') {
            [ordered]@{
                status = 'declared'
                effect = Get-DevConfigRegistryOperation -Setting $setting -Reset
                note = 'Uninstall target, not restoration of the previous machine state; other cleanup may also run.'
            }
        } else {
            [ordered]@{
                status = 'unknown'; effect = $null
                note = 'No standalone reset contract. Consult the script; preset changes are not rollback.'
            }
        }
        $title = if ($isPackage) {
            if ($record.displayName) { $record.displayName } else { $record.name }
        } elseif ($record.description) { $record.description } else { $record.name }
        $items.Add([ordered]@{
            id = $id
            title = $title
            description = if ($isPackage) { "Install or upgrade $title; package-specific setup may also run." } else { $record.description }
            groupId = $group
            order = $items.Count
            handler = $capability
            requiredCapabilities = @($capability)
            effect = $effect
            detection = [ordered]@{
                status = if ($isRegistry) { 'described' } else { 'unknown' }
                semantics = if ($isRegistry) { 'Registry value equality only; does not prove effective Windows behavior or applicability.' } else { 'Script-owned check; not exported for native evaluation.' }
            }
            reset = $reset
            applicability = [ordered]@{ status = 'unknown'; note = 'Runtime checks and policies remain script-owned.' }
            dependencies = [ordered]@{ status = 'unknown'; itemIds = @() }
            implications = [ordered]@{
                elevation = if ($isRegistry -and $record.keyPath -like 'HKLM\*') { 'required' } else { 'unknown' }
                restart = 'unknown'
                security = 'not-assessed'
            }
            sourceUrl = $record.url
            membership = [ordered]@{ standard = [bool]$record.partial; full = [bool]$record.full }
        })
    }
    $ids = @($items.id)
    if (@($ids | Select-Object -Unique).Count -ne $ids.Count) { throw 'Duplicate preset item identity.' }
    foreach ($item in $items) {
        if ($item.groupId -notin $groups.id) { throw "Unknown group for $($item.id)." }
    }
    $presets = @(
        foreach ($preset in @(@{ Id = 'standard'; Title = 'Standard'; Action = 'Partial' }, @{ Id = 'full'; Title = 'Full'; Action = 'Full' })) {
            [ordered]@{
                id = $preset.Id
                title = $preset.Title
                scriptAction = $preset.Action
                groupIds = @($Catalog.actions[$preset.Action] | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
                itemIds = @($items | Where-Object { $_.membership[$preset.Id] } | ForEach-Object { $_.id })
            }
        }
    )
    foreach ($item in $items) { $item.Remove('membership') }
    [ordered]@{
        '$comment' = 'Generated from unsigned src declarations. Description only, not a signed release or an execution plan.'
        schemaVersion = 2
        capabilityVersion = 1
        requiredCapabilities = @('registry.value/1', 'package.winget/1', 'script.step/1')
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
              'Full to Standard is not rollback. Unknown does not mean safe, inapplicable, or unsupported.')
        presets = $presets
        groups = $groups
        items = @($items)
    }
}

function Assert-DevConfigPresetReferences {
    param([Parameter(Mandatory)] $Description)
    foreach ($collection in @('items', 'groups', 'presets')) {
        $ids = @($Description[$collection].id)
        if (@($ids | Select-Object -Unique).Count -ne $ids.Count) { throw "Duplicate $collection identity." }
    }
    foreach ($item in $Description.items) {
        if ($item.groupId -notin $Description.groups.id) { throw "Unknown group for $($item.id)." }
        $expected = switch ($item.effect.kind) {
            'registry.set' { 'registry.value/1' }
            'package.winget' { 'package.winget/1' }
            'script.step' { 'script.step/1' }
            default { throw "Unsupported setup effect for $($item.id)." }
        }
        if ($item.handler -ne $expected -or $expected -notin $item.requiredCapabilities) {
            throw "Inconsistent handler/capability for $($item.id)."
        }
        foreach ($capability in $item.requiredCapabilities) {
            if ($capability -notin $Description.requiredCapabilities) { throw "Undeclared capability for $($item.id)." }
        }
    }
    foreach ($preset in $Description.presets) {
        $action = if ($preset.id -eq 'standard') { 'Partial' } else { 'Full' }
        if ($preset.scriptAction -ne $action) { throw "Incorrect script action for $($preset.id)." }
        foreach ($groupId in $preset.groupIds) {
            if ($groupId -notin $Description.groups.id) { throw "Unknown preset group $groupId." }
        }
        foreach ($itemId in $preset.itemIds) {
            $item = $Description.items | Where-Object { $_.id -ceq $itemId }
            if (-not $item -or $item.groupId -notin $preset.groupIds) { throw "Invalid preset item reference $itemId." }
        }
    }
}
