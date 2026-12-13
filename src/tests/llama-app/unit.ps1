$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')
. (Join-Path $PSScriptRoot '..\..\Workloads\_common\ai-support.ps1')

# --- install plan -------------------------------------------------------------
$plan = Resolve-LlamaAppInstallPlan -Architecture 'X64' -WindowsBuild 26100
Assert-Equal $plan.Architecture 'X64' 'Llama App should preserve the x64 architecture'
Assert-Equal $plan.PackageId 'HuggingFace.Llama' 'Llama App should use the official WinGet package'
Assert-True (-not $plan.RequiresCuda) 'Llama App must not depend on CUDA'

Assert-ThrowsLike {
    Resolve-LlamaAppInstallPlan -Architecture 'Arm64' -WindowsBuild 26100
} '*x64 MSIX*' 'Llama App should reject unsupported architectures'

Assert-ThrowsLike {
    Resolve-LlamaAppInstallPlan -Architecture 'X64' -WindowsBuild 19045
} '*requires Windows 11*' 'Llama App should reject Windows 10 builds'

$repeat = Resolve-LlamaAppInstallPlan -Architecture 'X64' -WindowsBuild 26100
Assert-Equal ($repeat | ConvertTo-Json -Compress) ($plan | ConvertTo-Json -Compress) 'Llama App plan should be idempotent'

# --- serve arguments ----------------------------------------------------------
$recommended = '--flash-attn auto --gpu-layers all --fit-ctx 32000'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '') $recommended 'Empty arguments should get the recommended defaults'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '  ') $recommended 'Whitespace-only arguments should get the recommended defaults'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '--threads 8') "--threads 8 $recommended" 'User arguments should be preserved before the defaults'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '--gpu-layers 5') '--gpu-layers 5 --flash-attn auto --fit-ctx 32000' 'An explicit GPU layer count should win'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '-ngl 5') '-ngl 5 --flash-attn auto --fit-ctx 32000' 'The short GPU layer alias should count as the long flag'
Assert-Equal (Merge-LlamaAppServeArguments -Existing '-fa on') '-fa on --gpu-layers all --fit-ctx 32000' 'The short flash attention alias should count as the long flag'
Assert-Equal (Merge-LlamaAppServeArguments -Existing $recommended) $recommended 'Merging should be idempotent'
Assert-Equal (Merge-LlamaAppServeArguments -Existing (Merge-LlamaAppServeArguments -Existing '--threads 4')) (Merge-LlamaAppServeArguments -Existing '--threads 4') 'A second merge should not change the result'

# --- endpoint -----------------------------------------------------------------
Assert-Equal (Get-LlamaAppLocalEndpoint) 'http://127.0.0.1:9931' 'Default endpoint should be loopback on the default port'
Assert-Equal (Get-LlamaAppLocalEndpoint -ServerPort 8080) 'http://127.0.0.1:8080' 'Custom port should be honored'
Assert-Equal (Get-LlamaAppLocalEndpoint -ListenAddress '0.0.0.0') 'http://127.0.0.1:9931' 'Wildcard binding should still be probed through loopback'
Assert-Equal (Get-LlamaAppLocalEndpoint -ListenAddress '192.168.1.5') 'http://192.168.1.5:9931' 'A specific address should be used as-is'

$custom = [pscustomobject]@{ ServerPort = 8080; ListenAddress = '0.0.0.0' }
Assert-Equal (Get-LlamaAppEndpointFromSettings -Settings $custom) 'http://127.0.0.1:8080' 'Settings wildcard binding should probe loopback on the configured port'
$partial = [pscustomobject]@{ ListenAddress = '127.0.0.1' }
Assert-Equal (Get-LlamaAppEndpointFromSettings -Settings $partial) 'http://127.0.0.1:9931' 'A missing port should fall back to the default'
Assert-Equal (Get-LlamaAppEndpointFromSettings -Settings $null) 'http://127.0.0.1:9931' 'Missing settings should fall back to the defaults'

# --- settings write path ------------------------------------------------------
$tempSettings = Join-Path ([IO.Path]::GetTempPath()) ("llama-app-unit-" + [guid]::NewGuid().ToString('N') + '.json')
try {
    @{ CustomServeArguments = '--threads 4'; ServerPort = 9931; LaunchAtStartup = $false } |
        ConvertTo-Json | Set-Content -LiteralPath $tempSettings -Encoding utf8
    $change = Set-LlamaAppServeArguments -Path $tempSettings
    Assert-True ($null -ne $change) 'Settings with missing flags should change'
    Assert-Equal $change.Before '--threads 4' 'The change should report the previous arguments'
    Assert-Equal $change.After '--threads 4 --flash-attn auto --gpu-layers all --fit-ctx 32000' 'The change should report the merged arguments'
    $written = Get-Content -LiteralPath $tempSettings -Raw | ConvertFrom-Json
    Assert-Equal $written.CustomServeArguments $change.After 'The merged arguments should be persisted'
    Assert-Equal $written.ServerPort 9931 'Unrelated settings should be preserved'
    Assert-True ($null -eq (Set-LlamaAppServeArguments -Path $tempSettings)) 'A second write should be a no-op'
} finally {
    Remove-Item -LiteralPath $tempSettings -Force -ErrorAction SilentlyContinue
}

# --- settings path ------------------------------------------------------------
$settingsPath = Get-LlamaAppSettingsPath -PackageFamilyName 'Test.LlamaApp_abc123' -LocalAppData 'C:\Users\Test\AppData\Local'
Assert-Equal $settingsPath 'C:\Users\Test\AppData\Local\Packages\Test.LlamaApp_abc123\LocalCache\Local\Llama\settings.json' 'Settings path should follow the packaged app layout'
Assert-ThrowsLike {
    Get-LlamaAppSettingsPath -PackageFamilyName 'Test.LlamaApp_abc123' -LocalAppData ''
} '*LOCALAPPDATA*' 'A missing LOCALAPPDATA should fail actionably'

# --- activation identity -------------------------------------------------------
Assert-Equal (Get-LlamaAppUserModelId -PackageFamilyName 'Test.LlamaApp_abc123' -ApplicationId 'App') 'Test.LlamaApp_abc123!App' 'AUMID should join the family name and application id'
$tempManifest = Join-Path ([IO.Path]::GetTempPath()) ("llama-manifest-" + [guid]::NewGuid().ToString('N') + '.xml')
try {
    Set-Content -LiteralPath $tempManifest -Value '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Applications><Application Id="App" Executable="LlamaApp.exe" /></Applications></Package>' -Encoding utf8
    Assert-Equal (Get-LlamaAppApplicationId -ManifestPath $tempManifest) 'App' 'Manifest should yield the application id'
    Set-Content -LiteralPath $tempManifest -Value '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Applications /></Package>' -Encoding utf8
    Assert-ThrowsLike { Get-LlamaAppApplicationId -ManifestPath $tempManifest } '*no application entry*' 'A manifest without an application should fail actionably'
} finally {
    Remove-Item -LiteralPath $tempManifest -Force -ErrorAction SilentlyContinue
}

# --- catalog ------------------------------------------------------------------
$component = (Get-AiCatalogData).Components.LlamaApp
Assert-Equal $component.PackageId 'HuggingFace.Llama' 'Catalog should track the official package'
Assert-Equal $component.SourceType 'winget' 'Llama App should be acquired through WinGet'
Assert-Equal ($component.Architectures -join ',') 'X64' 'Catalog should declare the x64-only MSIX'

# --- install script contract ---------------------------------------------------
$installScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\llama-app\install.ps1') -Raw
Assert-True ($installScript -match '\[switch\]\s*\$SkipLaunchSmoke') 'Llama App should expose launch-smoke opt-out'
Assert-True ($installScript -match '\[switch\]\s*\$PlanOnly') 'Llama App should expose portable plan mode'
Assert-True ($installScript -match 'Ensure-AiWingetPackage') 'Llama App should use direct package acquisition'
Assert-True ($installScript -match 'Assert-AiAdministrator') 'Llama App should require elevation outside plan mode'
Assert-True ($installScript -match 'Wait-LlamaAppServer') 'Llama App should verify its local server'
Assert-True ($installScript -match 'Stop-LlamaAppProcesses') 'Llama App should stop only the processes it started'
Assert-True ($installScript -match 'Merge-LlamaAppServeArguments') 'Llama App should tune serve arguments'
Assert-True ($installScript -match 'Get-LlamaAppEndpointFromSettings') 'Llama App should probe the endpoint the app actually uses'
Assert-True ($installScript -match 'shell:AppsFolder') 'Llama App should activate the packaged app by AUMID'
Assert-True ($installScript -match 'explorer\.exe') 'Llama App should launch through the unelevated shell'
Assert-True ($installScript -notmatch '\$alias') 'Llama App should not depend on the execution alias'
Assert-True ($installScript -match "Get-AiDefaultReportPath -Id 'llama-app'") 'Llama App should write the default report'
Assert-True ($installScript -notmatch 'apply-configuration') 'Llama App should not use winget configure'
Assert-True ($installScript.IndexOf('Microsoft.VCRedist.2015+') -lt $installScript.IndexOf('Ensure-AiWingetPackage -Id $plan.PackageId')) 'VC++ should be acquired before the app'

# --- entry point and manifest ---------------------------------------------------
$setupScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\Workloads\llama-app\setup.ps1') -Raw
Assert-True ($setupScript -match '-Scenario llama-app') 'Llama App setup should route through its scenario'

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\manifest.yml') -Raw
Assert-True ($manifest -match '(?m)^\s*- id: llama-app\s*$') 'Manifest should list the Llama App flow'
Assert-True ($manifest -match 'Workloads/llama-app/install\.ps1') 'Manifest should point at the Llama App installer'

$bootstrap = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\windows-dev-config\bootstrap.ps1') -Raw
Assert-True ($bootstrap -match "'llama-app'") 'Bootstrap should accept the Llama App scenario'

# --- probe ---------------------------------------------------------------------
$probe = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'probe.ps1') -Raw
$expected = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'expected.txt') -Raw).Trim()
Assert-Equal $expected 'Llama App ready' 'Probe expected output should be stable'
Assert-True ($probe -match [regex]::Escape("'$expected'")) 'Probe should print the expected line'
Assert-True ($probe -match 'Merge-LlamaAppServeArguments') 'Probe should confirm the tuned serve arguments'

Write-Output "UNIT_OK: llama-app ($script:AssertionCount assertions)"
