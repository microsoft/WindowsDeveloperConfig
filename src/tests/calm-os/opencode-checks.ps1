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

# --- write and verify -----------------------------------------------------------
$root = Join-Path ([IO.Path]::GetTempPath()) ("opencode-config-" + [guid]::NewGuid().ToString('N'))
$path = Join-Path $root 'opencode.json'
try {
    Assert-True (-not (Test-DevConfigOpencodeMcpServers -Path $path)) 'A missing config should not verify'
    Set-DevConfigOpencodeMcpServers -Path $path
    Assert-True (Test-DevConfigOpencodeMcpServers -Path $path) 'A written config should verify'
    $written = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Assert-Equal @($written.mcp.servers.PSObject.Properties).Count 12 'The written config should carry every server'

    # Merge again with a customized entry and confirm the backup and preservation.
    $written.mcp.servers.memory.command = @('C:\Custom\npx.cmd', 'custom')
    $written | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
    Set-DevConfigOpencodeMcpServers -Path $path
    $rewritten = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    Assert-Equal $rewritten.mcp.servers.memory.command[0] 'C:\Custom\npx.cmd' 'A customized server should survive a rewrite'
    Assert-True (@(Get-ChildItem $root -Filter 'opencode.json.bak-*').Count -ge 1) 'A rewrite should keep a backup'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output "UNIT_OK: opencode-phase ($($script:AssertionCount) assertions)"
