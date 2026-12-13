$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..\..\Workloads\_common\ai-support.ps1')

$package = Get-LlamaAppInstalledPackage
if (-not $package) {
    throw 'The Llama App package is not installed.'
}
$settingsPath = Get-LlamaAppSettingsPath -PackageFamilyName $package.PackageFamilyName
if (Test-Path -LiteralPath $settingsPath) {
    $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
    $current = [string]$settings.CustomServeArguments
    $merged = Merge-LlamaAppServeArguments -Existing $current
    if ($merged -ne $current) {
        throw "The Llama App serve arguments are missing recommended GPU settings: '$current'."
    }
}

Write-Output 'Llama App ready'
