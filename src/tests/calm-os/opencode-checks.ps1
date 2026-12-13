$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '..\_harness\assertions.ps1')
. (Join-Path $PSScriptRoot '..\..\windows-dev-config\steps\opencode.ps1')

# --- config path ---------------------------------------------------------------
Assert-Equal (Get-DevConfigOpencodeConfigPath -UserProfile 'C:\Users\Test') 'C:\Users\Test\.config\opencode\opencode.json' 'Config path should follow the user profile'
Assert-ThrowsLike { Get-DevConfigOpencodeConfigPath -UserProfile '' } '*USERPROFILE*' 'A missing profile should fail actionably'

# --- server catalog ------------------------------------------------------------
$servers = Get-DevConfigOpencodeMcpServers -UserProfile 'C:\Users\Test'
Assert-Equal $servers.Count 12 'All expected MCP servers should be declared'
foreach ($name in 'context7', 'memory', 'sequential-thinking', 'git', 'github', 'vercel', 'opencode', 'desktop-commander', 'filesystem', 'fetch', 'browse', 'nvidia-app') {
    Assert-True $servers.Contains($name) "MCP server $name should be declared"
}
Assert-Equal $servers['filesystem'].command[-1] 'C:\Users\Test' 'Filesystem server should be rooted at the user profile'
Assert-Equal $servers['browse'].command[0] 'C:\Users\Test\.local\bin\browse.exe' 'Browse server should use the profile-local tool'
Assert-Equal $servers['browse'].cwd 'C:\Users\Test' 'Browse server should run from the user profile'
Assert-Equal $servers['git'].protocol '2026-07-28' 'Git server should pin the current MCP protocol'
Assert-Equal $servers['vercel'].type 'remote' 'Vercel server should be remote'

# --- provider catalog ------------------------------------------------------------
$providers = Get-DevConfigOpencodeProviders
foreach ($name in 'llama-app', 'local-gpu', 'local-npu', 'openai', 'anthropic', 'google', 'deepseek', 'moonshotai', 'nvidia', 'openrouter', 'mistral', 'zai') {
    Assert-True $providers.Contains($name) "Provider $name should be declared"
}
foreach ($name in 'llama-app', 'local-gpu', 'local-npu') {
    Assert-True ($providers[$name].settings.baseURL -match '127\.0\.0\.1') "Local provider $name should target this machine"
}
foreach ($name in 'openai', 'anthropic', 'google') {
    Assert-True ($providers[$name].env.Count -gt 0) "Cloud provider $name should read an environment variable"
}
$providerText = $providers | ConvertTo-Json -Depth 10
Assert-True ($providerText -notmatch 'sk-[A-Za-z0-9]') 'Providers must not embed API keys'

# --- JSON object conversion ----------------------------------------------------
$converted = ConvertTo-DevConfigJsonObject -Value ([ordered]@{ a = 1; nested = [ordered]@{ b = @(1, 2) } })
Assert-Equal $converted.a 1 'Dictionary values should convert to properties'
Assert-Equal $converted.nested.b[1] 2 'Nested lists should convert recursively'

# --- merge ---------------------------------------------------------------------
$empty = [pscustomobject]@{ '$schema' = 'https://opencode.ai/config.json' }
$merged = Merge-DevConfigOpencodeMcp -Config $empty -Servers $servers
Assert-Equal @($merged.mcp.servers.PSObject.Properties).Count 12 'Every server should be added to an empty config'
Assert-Equal $merged.'$schema' 'https://opencode.ai/config.json' 'The schema property should be preserved'

$custom = 'C:\Custom\uv.exe'
$existing = [pscustomobject]@{ mcp = [pscustomobject]@{ servers = [pscustomobject]@{ git = [pscustomobject]@{ type = 'local'; command = @($custom, 'serve') } } } }
$mergedExisting = Merge-DevConfigOpencodeMcp -Config $existing -Servers $servers
Assert-Equal $mergedExisting.mcp.servers.git.command[0] $custom 'An existing server must never be replaced'
Assert-Equal @($mergedExisting.mcp.servers.PSObject.Properties).Count 12 'Missing servers should still be added'

$legacy = [pscustomobject]@{ mcp = [pscustomobject]@{ memory = [pscustomobject]@{ type = 'local'; command = @('C:\Legacy\npx.cmd', 'memory') } } }
$mergedLegacy = Merge-DevConfigOpencodeMcp -Config $legacy -Servers $servers
Assert-True (-not $mergedLegacy.mcp.servers.PSObject.Properties['memory']) 'A deprecated top-level server must not be duplicated under servers'
Assert-Equal @($mergedLegacy.mcp.servers.PSObject.Properties).Count 11 'Only the remaining servers should be added'

$once = Merge-DevConfigOpencodeMcp -Config ([pscustomobject]@{}) -Servers $servers
$twice = Merge-DevConfigOpencodeMcp -Config $once -Servers $servers
Assert-Equal ($twice | ConvertTo-Json -Depth 20 -Compress) ($once | ConvertTo-Json -Depth 20 -Compress) 'Merging should be idempotent'

# --- provider merge -------------------------------------------------------------
$emptyProviders = [pscustomobject]@{}
$mergedProviders = Merge-DevConfigOpencodeProviders -Config $emptyProviders -Providers $providers
Assert-Equal @($mergedProviders.providers.PSObject.Properties).Count $providers.Count 'Every provider should be added to an empty config'
$existingProvider = [pscustomobject]@{ providers = [pscustomobject]@{ 'openai' = [pscustomobject]@{ name = 'Mine'; env = @('MY_KEY'); package = 'custom' } } }
$mergedExistingProvider = Merge-DevConfigOpencodeProviders -Config $existingProvider -Providers $providers
Assert-Equal $mergedExistingProvider.providers.openai.name 'Mine' 'An existing provider must never be replaced'
$twiceProviders = Merge-DevConfigOpencodeProviders -Config $mergedProviders -Providers $providers
Assert-Equal ($twiceProviders | ConvertTo-Json -Depth 20 -Compress) ($mergedProviders | ConvertTo-Json -Depth 20 -Compress) 'Provider merging should be idempotent'

# --- write and verify -----------------------------------------------------------
$root = Join-Path ([IO.Path]::GetTempPath()) ("opencode-config-" + [guid]::NewGuid().ToString('N'))
$path = Join-Path $root 'opencode.json'
try {
    Assert-True (-not (Test-DevConfigOpencodeConfig -Path $path)) 'A missing config should not verify'
    Set-DevConfigOpencodeConfig -Path $path
    Assert-True (Test-DevConfigOpencodeConfig -Path $path) 'A written config should verify'
    Assert-True (-not (Test-DevConfigOpencodeConfig -Path $path -IncludeProviders)) 'Providers should be reported missing when not requested'
    $written = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Assert-Equal @($written.mcp.servers.PSObject.Properties).Count 12 'The written config should carry every server'

    Set-DevConfigOpencodeConfig -Path $path -IncludeProviders
    Assert-True (Test-DevConfigOpencodeConfig -Path $path -IncludeProviders) 'A config with providers should verify'
    $withProviders = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Assert-Equal @($withProviders.providers.PSObject.Properties).Count $providers.Count 'The written config should carry every provider'

    # Merge again with a customized entry and confirm the backup and preservation.
    $withProviders.mcp.servers.memory.command = @('C:\Custom\npx.cmd', 'custom')
    $withProviders | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
    Set-DevConfigOpencodeConfig -Path $path -IncludeProviders
    $rewritten = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Assert-Equal $rewritten.mcp.servers.memory.command[0] 'C:\Custom\npx.cmd' 'A customized server should survive a rewrite'
    Assert-True (@(Get-ChildItem $root -Filter 'opencode.json.bak-*').Count -ge 1) 'A rewrite should keep a backup'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output "UNIT_OK: opencode-phase ($($script:AssertionCount) assertions)"
