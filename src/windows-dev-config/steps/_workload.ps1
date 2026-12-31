<#
.SYNOPSIS
  Loads a workload from definitions.json and runs its phases.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Workloads come from definitions.json (see _definitions.ps1); this turns one into the phases to run for an action.
# How each phase is implemented stays here, not in the definitions: steps\<phase id>.ps1 defines Invoke-<phase id
# without dashes>Phase (PowerShell names ignore case, so registry-system is Invoke-RegistrySystemPhase), and a phase
# that takes a workload's list receives it in the parameter named for its input.
function Get-DevConfigPhaseFunctionName {
    param([Parameter(Mandatory)] [string] $Id)
    return "Invoke-$(($Id -split '-' | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) }) -join '')Phase"
}$Script:DevConfigPhaseInputParameters = @{ packages = 'Packages'; components = 'Components'; extensions = 'Extensions' }

function Get-DevConfigWorkload {
    param(
        [Parameter(Mandatory)] [string] $Workload,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full'
    )
    $definitions = Get-DevConfigDefinitions
    $engine = @($definitions['workloads'] | Where-Object { $_['kind'] -eq 'devconfig' })
    $record = @($engine | Where-Object { $_['id'] -eq $Workload })
    if ($record.Count -ne 1) {
        throw "There is no '$Workload' workload. Available workloads: $(@($engine | ForEach-Object { $_['id'] }) -join ', ')."
    }
    $record = $record[0]
    $name = $record['name']
    if (@($record['actions']) -notcontains $Action) {
        throw "The $name workload supports -Action $(@($record['actions']) -join ', ') only."
    }
    $minimum = if ($record.Contains('minimumOSVersion')) { Resolve-DevConfigAlternative -Value $record['minimumOSVersion'] -What "the $name minimum Windows version" }
    if ($minimum) {
        $current = [Environment]::OSVersion.Version
        if ($current -lt [version]$minimum) {
            throw "The $name workload needs Windows $minimum or later. This machine runs $current."
        }
    }

    $entries = @($record['phases'] | Where-Object { -not $_.Contains('actions') -or @($_['actions']) -contains $Action })
    if ($Action -eq 'Uninstall' -and $record.Contains('uninstallPhaseOrder')) {
        $order = @($record['uninstallPhaseOrder'])
        $entries = @($order | ForEach-Object { $id = $_; $entries | Where-Object { $_['phase'] -eq $id } })
    }
    $phases = foreach ($entry in $entries) {
        $phase = Get-DevConfigPhaseDefinition -Id $entry['phase']

        $title = $entry['title']
        if ($entry.Contains('titles') -and $entry['titles'].Contains($Action)) { $title = $entry['titles'][$Action] }
        $resolved = @{ Id = $entry['phase']; File = "$($entry['phase']).ps1"; Function = Get-DevConfigPhaseFunctionName -Id $entry['phase']; Title = $title }
        if ($entry.Contains('steps')) { $resolved.Steps = @($entry['steps']) }
        if ($phase.Contains('input')) {
            $field = [string]$phase['input']
            if (-not $entry.Contains($field)) { throw "The $name workload's $($entry['phase']) phase lists no $field." }
            # A value can depend on the machine, such as the MSVC tools for its architecture.
            $resolved.Parameters = @{ $Script:DevConfigPhaseInputParameters[$field] = @($entry[$field] | ForEach-Object { Resolve-DevConfigAlternative -Value $_ -What "the $name workload's $field" }) }
        }
        $resolved
    }
    $definition = @{ Name = $name; Actions = @($record['actions']); Phases = @($phases) }
    foreach ($key in 'setupNote', 'uninstallWarning', 'notes') {
        if ($record.Contains($key) -and $null -ne $record[$key]) { $definition[$key.Substring(0, 1).ToUpperInvariant() + $key.Substring(1)] = $record[$key] }
    }
    if ($minimum) { $definition.MinimumOSVersion = $minimum }
    return $definition
}
# Parameters come from the workload; a phase that declares -OrchestratorPath also receives the orchestrator's path.
function Resolve-DevConfigWorkloadPhase {
    param(
        [Parameter(Mandatory)] [hashtable] $Phase,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $scriptPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OrchestratorPath)
    $phasePath = Join-Path (Split-Path -Parent $scriptPath) "steps\$($Phase['File'])"
    $command = Get-Command -Name $Phase['Function'] -CommandType Function -ErrorAction SilentlyContinue
    if (-not $command -or $command.ScriptBlock.File -ne $phasePath) {
        throw "$($Phase['File']) does not define $($Phase['Function'])."
    }

    $parameters = @{}
    if ($Phase['Parameters']) {
        foreach ($name in $Phase['Parameters'].Keys) {
            if (-not $command.Parameters.ContainsKey($name)) {
                throw "$($Phase['Function']) has no -$name parameter, so the workload cannot pass it."
            }
            $parameters[$name] = $Phase['Parameters'][$name]
        }
    }
    if ($command.Parameters.ContainsKey('OrchestratorPath')) {
        $parameters['OrchestratorPath'] = $OrchestratorPath
    }

    # A missing mandatory value would otherwise stop the run at a parameter prompt.
    foreach ($parameter in $command.Parameters.Values) {
        $mandatory = @($parameter.Attributes | Where-Object { $_ -is [Parameter] -and $_.Mandatory }).Count -gt 0
        if ($mandatory -and -not $parameters.ContainsKey($parameter.Name)) {
            throw "$($Phase['Function']) requires -$($parameter.Name), so the workload must set it in Parameters."
        }
    }
    return @{ Command = $command; Parameters = $parameters }
}

function Invoke-DevConfigWorkloadPhase {
    param(
        [Parameter(Mandatory)] [hashtable] $Phase,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $resolved = Resolve-DevConfigWorkloadPhase -Phase $Phase -OrchestratorPath $OrchestratorPath
    $parameters = $resolved.Parameters

    $Script:DevConfigPhaseSteps = $Phase['Steps']
    $Script:DevConfigPhaseName = $Phase['Id']
    try {
        & $resolved.Command @parameters
    } finally {
        $Script:DevConfigPhaseSteps = $null
        $Script:DevConfigPhaseName = ''
    }
}

# The ordered plan a workload runs for each action, as phases record it without checking or changing anything. Each
# record has the step's id, its action, and the -Skip ids that leave it out.
function Get-DevConfigWorkloadPlan {
    param(
        [Parameter(Mandatory)] [string] $Workload,
        [Parameter(Mandatory)] [string[]] $Actions,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $scriptPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OrchestratorPath)
    $stepsDir = Join-Path (Split-Path -Parent $scriptPath) 'steps'
    $records = [Collections.Generic.List[object]]::new()
    $savedAction = $Script:DevConfigAction
    try {
        foreach ($action in $Actions) {
            $Script:DevConfigAction = $action
            $phases = @((Get-DevConfigWorkload -Workload $Workload -Action $action)['Phases'])
            # Load every phase first, as dev-config.ps1 does, because one phase can use another's script variables.
            foreach ($phase in $phases) {
                . (Join-Path $stepsDir $phase['File'])
            }
            foreach ($phase in $phases) {
                $resolved = Resolve-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath $OrchestratorPath
                $parameters = $resolved.Parameters
                $Script:DevConfigPhaseSteps = $phase['Steps']
                $Script:DevConfigPhaseName = $phase['Id']
                $Script:DevConfigPlanRecord = $records
                $Script:DevConfigPlanRecordDone = $false
                try {
                    & $resolved.Command @parameters
                } catch {
                    if (-not $Script:DevConfigPlanRecordDone) { throw }
                }
            }
        }
    } finally {
        $Script:DevConfigAction = $savedAction
        $Script:DevConfigPhaseSteps = $null
        $Script:DevConfigPhaseName = ''
        $Script:DevConfigPlanRecord = $null
        $Script:DevConfigPlanRecordDone = $false
    }
    return $records.ToArray()
}

# Lists every id -Skip accepts for a workload: the steps, settings, and packages any of its actions can run.
function Get-DevConfigWorkloadSkipIds {
    param(
        [Parameter(Mandatory)] [string] $Workload,
        [Parameter(Mandatory)] [string[]] $Actions,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($record in @(Get-DevConfigWorkloadPlan -Workload $Workload -Actions $Actions -OrchestratorPath $OrchestratorPath)) {
        foreach ($id in $record.SkipIds) { [void]$ids.Add($id) }
    }
    return @($ids | Sort-Object)
}

# Which phases (Machine, User) each of the workload's phases has steps for, in phase order, for the current action.
# Phases must already be loaded. As for the plan, phases only record their steps here.
function Get-DevConfigWorkloadPhaseScopes {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Phases,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $result = [Collections.Generic.List[object]]::new()
    try {
        foreach ($phase in $Phases) {
            $resolved = Resolve-DevConfigWorkloadPhase -Phase $phase -OrchestratorPath $OrchestratorPath
            $parameters = $resolved.Parameters
            $records = [Collections.Generic.List[object]]::new()
            $Script:DevConfigPhaseSteps = $phase['Steps']
            $Script:DevConfigPhaseName = $phase['Id']
            $Script:DevConfigPlanRecord = $records
            $Script:DevConfigPlanRecordDone = $false
            try {
                & $resolved.Command @parameters
            } catch {
                if (-not $Script:DevConfigPlanRecordDone) { throw }
            }
            $result.Add([pscustomobject]@{ Phase = $phase; Scopes = @($records | ForEach-Object { $_.Scope } | Select-Object -Unique) })
        }
    } finally {
        $Script:DevConfigPhaseSteps = $null
        $Script:DevConfigPhaseName = ''
        $Script:DevConfigPlanRecord = $null
        $Script:DevConfigPlanRecordDone = $false
    }
    return $result.ToArray()
}

# Unknown ids stop the run before anything changes, so a typo cannot quietly apply an item the caller left out.
function Assert-DevConfigWorkloadSkipIds {
    param(
        [Parameter(Mandatory)] [string[]] $Skip,
        [Parameter(Mandatory)] [string] $Workload,
        [Parameter(Mandatory)] [string[]] $Actions,
        [Parameter(Mandatory)] [string] $OrchestratorPath
    )
    $known = Get-DevConfigWorkloadSkipIds -Workload $Workload -Actions $Actions -OrchestratorPath $OrchestratorPath
    $unknown = @($Skip | Where-Object { $known -notcontains $_ })
    if ($unknown.Count -gt 0) {
        throw "The $Workload workload has no item called $($unknown -join ', '), so nothing was changed. -Skip accepts: $($known -join ', ')."
    }
}
