<#
.SYNOPSIS
  Install the Llama App (Hugging Face's llama.cpp tray app), tune its serve arguments, and verify its local server starts.

.PARAMETER SkipLaunchSmoke
  Skip launching the app and waiting for its local inference server. The install then verifies only the package and settings and does not claim workload readiness.
#>
[CmdletBinding()]
param(
    [switch] $SkipLaunchSmoke,
    [switch] $PlanOnly,
    [string] $ReportPath = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\_common\direct-setup.ps1')
. (Join-Path $PSScriptRoot '..\_common\ai-report.ps1')

$architecture = Get-DevConfigArchitecture
$component = (Get-AiCatalogData).Components.LlamaApp
$report = New-AiWorkloadReport -Id 'llama-app' -Request @{
    SkipLaunchSmoke = [bool]$SkipLaunchSmoke
    PlanOnly        = [bool]$PlanOnly
}
if (-not $ReportPath) {
    $ReportPath = Get-AiDefaultReportPath -Id 'llama-app'
}
trap {
    Write-AiFailureReport -Report $report -Path $ReportPath -ErrorRecord $_
    throw $_
}

try {
    $plan = Resolve-LlamaAppInstallPlan -Architecture $architecture -WindowsBuild (Get-WindowsBuildNumber)
} catch {
    if ($PlanOnly) {
        [void]$report.result.blockers.Add($_.Exception.Message)
        Complete-AiWorkloadReport -Report $report -Ready $false -Path $ReportPath
        Write-Host 'PLAN_UNSUPPORTED: llama-app'
        return
    }
    throw
}
if (-not $PlanOnly) {
    Assert-AiAdministrator
}
Write-Host "Llama App plan: $($plan.Architecture), WinGet $($plan.PackageId), CUDA not required"

$vcRedistPackage = Ensure-AiWingetPackage -Id "Microsoft.VCRedist.2015+.$($architecture.ToLowerInvariant())" -PlanOnly:$PlanOnly
Add-AiReportAcquisition -Report $report -Entry ([ordered]@{
    component      = 'Visual C++ Redistributable'
    sourceType     = 'winget'
    packageId      = $vcRedistPackage.Id
    architecture   = $architecture
    action         = $vcRedistPackage.Action
    packageEvidence = $(if ($PlanOnly) { $null } else { $vcRedistPackage.Evidence })
})
$package = Ensure-AiWingetPackage -Id $plan.PackageId -PlanOnly:$PlanOnly
Add-AiReportAcquisition -Report $report -Entry ([ordered]@{
    component        = $component.Component
    vendor           = $component.Vendor
    architecture     = $architecture
    maturity         = $component.Maturity
    sourceType       = $component.SourceType
    packageId        = $component.PackageId
    versionPolicy    = $component.VersionPolicy
    integrity        = $component.Integrity
    cachePath        = $component.CachePath
    installPath      = $component.InstallPath
    reasonNormalChannelInsufficient = $component.NormalChannelLimitation
    expectedStableSource = $component.ExpectedStableSource
    migrationTrigger = $component.MigrationTrigger
    cleanupUpgrade   = $component.CleanupUpgrade
    action           = $package.Action
    packageEvidence  = $(if ($PlanOnly) { $null } else { $package.Evidence })
})

$recommendedArguments = Merge-LlamaAppServeArguments -Existing ''
if ($PlanOnly) {
    Add-AiReportPhase -Report $report -Name 'serve-arguments' -Status 'planned' -Evidence @{ recommended = $recommendedArguments }
    Add-AiReportPhase -Report $report -Name 'server-launch' -Status $(if ($SkipLaunchSmoke) { 'skipped' } else { 'planned' }) -Evidence @{ endpoint = (Get-LlamaAppLocalEndpoint) }
    Complete-AiWorkloadReport -Report $report -Ready $false -Path $ReportPath
    Write-Host 'PLAN_OK: llama-app'
    return
}

Update-DevConfigSessionPath
$appPackage = Get-LlamaAppInstalledPackage
if (-not $appPackage) {
    throw 'The Llama App package is not registered after installation.'
}
$settingsPath = Get-LlamaAppSettingsPath -PackageFamilyName $appPackage.PackageFamilyName
$preExistingIds = @(Get-LlamaAppProcesses | Select-Object -ExpandProperty Id)
# The app may use a custom port or bind address; probe what it actually uses.
$settings = $null
if (Test-Path -LiteralPath $settingsPath) {
    $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
}
$endpoint = Get-LlamaAppEndpointFromSettings -Settings $settings

$launchEvidence = $null
$settingsEvidence = $null
if ($SkipLaunchSmoke) {
    Write-Warning 'LLAMA_APP_LAUNCH_SMOKE_SKIPPED: the app was not launched, so no server evidence was collected.'
} else {
    $applicationId = Get-LlamaAppApplicationId -ManifestPath (Join-Path $appPackage.InstallLocation 'AppxManifest.xml')
    $aumid = Get-LlamaAppUserModelId -PackageFamilyName $appPackage.PackageFamilyName -ApplicationId $applicationId

    if ($preExistingIds.Count) {
        Write-Host 'The Llama App is already running; using its server and leaving it open.'
        $models = Wait-LlamaAppServer -Endpoint $endpoint
        $launchEvidence = @{ endpoint = $endpoint; models = $models; startedByWorkload = $false; tunedModels = $null; tunedArgumentsVerified = $false }
    } else {
        # Explorer runs as the signed-in user, so the app starts outside this elevated setup process.
        Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid" | Out-Null
        $models = Wait-LlamaAppServer -Endpoint $endpoint
        $newIds = @(Get-LlamaAppProcesses | Where-Object { $_.Id -notin $preExistingIds } | Select-Object -ExpandProperty Id)
        Stop-LlamaAppProcesses -Id $newIds
        # Wait for the port to close so the verifying launch binds it again.
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $deadline) {
            try { $null = Invoke-RestMethod -Uri "$endpoint/v1/models" -TimeoutSec 2 -ErrorAction Stop; Start-Sleep -Seconds 1 } catch { break }
        }
        $launchEvidence = @{ endpoint = $endpoint; models = $models; startedByWorkload = $true; tunedModels = $null; tunedArgumentsVerified = $false }

        if (Test-Path -LiteralPath $settingsPath) {
            $change = Set-LlamaAppServeArguments -Path $settingsPath
            $settingsEvidence = @{
                path    = $settingsPath
                changed = [bool]$change
            }
            if ($change) {
                $settingsEvidence.before = $change.Before
                $settingsEvidence.after = $change.After
                # Prove the tuned arguments actually start the server.
                Start-Process -FilePath 'explorer.exe' -ArgumentList "shell:AppsFolder\$aumid" | Out-Null
                $tunedModels = Wait-LlamaAppServer -Endpoint $endpoint
                $newIds = @(Get-LlamaAppProcesses | Where-Object { $_.Id -notin $preExistingIds } | Select-Object -ExpandProperty Id)
                Stop-LlamaAppProcesses -Id $newIds
                $launchEvidence.tunedModels = $tunedModels
                $launchEvidence.tunedArgumentsVerified = $true
            }
        } else {
            Write-Warning 'The Llama App did not create its settings file, so the serve arguments were left at their defaults.'
        }
    }
}

Add-AiReportPhase -Report $report -Name 'serve-arguments' -Status $(if ($settingsEvidence) { 'ready' } else { 'skipped' }) -Evidence $settingsEvidence
Add-AiReportPhase -Report $report -Name 'server-launch' -Status $(if ($launchEvidence) { 'ready' } else { 'skipped' }) -Evidence $launchEvidence
if ($launchEvidence) {
    $report.acceptance.serverLaunch = [ordered]@{
        endpoint      = $launchEvidence.endpoint
        models        = $launchEvidence.models
        tunedModels   = $launchEvidence.tunedModels
        startedByWorkload = $launchEvidence.startedByWorkload
        settingsPath  = $settingsPath
    }
}
Complete-AiWorkloadReport -Report $report -Ready (-not $SkipLaunchSmoke) -Path $ReportPath
Write-Host 'INSTALL_OK: llama-app'
